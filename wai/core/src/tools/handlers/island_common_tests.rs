use super::*;
use crate::tools::handlers::island_common::WrapupFork;
use crate::tools::handlers::island_forwarded;
use crate::tools::handlers::island_jobs::IslandJobs;
use crate::tools::handlers::island_jobs::JobStore;
use crate::tools::handlers::island_memory::ProfileEvent;
use crate::tools::handlers::island_memory::history_text;
use crate::tools::handlers::island_session_memory::IslandSessionMemory;
use crate::tools::handlers::island_session_memory::SidechatMemoryStore;
use pretty_assertions::assert_eq;
use serde_json::json;

#[test]
fn island_schema_contract() {
    for def in all_defs() {
        let schema = &def.input_schema;
        assert_eq!(schema["type"], "object", "{}", def.name);
        let properties = schema["properties"].as_object().unwrap();
        for key in schema["required"].as_array().into_iter().flatten() {
            assert!(
                properties.contains_key(key.as_str().unwrap()),
                "{}",
                def.name
            );
        }
        assert!(!properties.contains_key("credential_hosts"));
        assert_ne!(def.name, crate::tools::credential_vault::USE_CONFIRM_TOOL);
        assert!(!def.description.trim().is_empty());
    }
}

fn all_defs() -> Vec<IslandToolDef> {
    ISLAND_GROUPS
        .iter()
        .flat_map(|(_, defs, _)| defs.iter().cloned())
        .collect()
}

fn side_caller() -> Caller {
    Caller::fixed("t-1", "side", "查代理")
}

#[test]
fn every_island_tool_has_a_valid_spec_and_approval_class() {
    for (_, defs, factory) in ISLAND_GROUPS.iter() {
        assert!(!defs.is_empty());
        for def in defs {
            let handler = IslandToolHandler::new(def.clone(), factory());
            assert_eq!(handler.tool_name(), ToolName::plain(&def.name));
        }
    }
}

#[test]
fn approval_classes_match_the_former_mcp_annotations() {
    let class = |name: &str| {
        all_defs()
            .into_iter()
            .find(|d| d.name == name)
            .map(|d| d.approval)
    };
    assert_eq!(class("recall"), Some(ApprovalClass::ReadOnly));
    assert_eq!(class("remember"), Some(ApprovalClass::SafeWrite));
    assert_eq!(class("jobs_remove"), Some(ApprovalClass::Destructive));
    assert_eq!(class("jobs_run"), Some(ApprovalClass::SafeWrite));
    assert_eq!(class("read_sidechat"), Some(ApprovalClass::ReadOnly));
    assert_eq!(class("internal_context"), Some(ApprovalClass::ReadOnly));
    for name in ["internal_watch", "internal_unwatch"] {
        assert_eq!(class(name), Some(ApprovalClass::SafeWrite), "{name}");
    }
    // 开单与汇报本身不弹卡,bot 里的动作由它自己的审批档把关。
    for name in [
        "ticket_open",
        "ticket_send",
        "ticket_end",
        "ticket_report",
        "ticket_handback",
    ] {
        assert_eq!(class(name), Some(ApprovalClass::SafeWrite), "{name}");
    }
    for name in ["ticket_read", "ticket_list"] {
        assert_eq!(class(name), Some(ApprovalClass::ReadOnly), "{name}");
    }
    // 凭证的取用与保存由岛在会话里弹自己的卡,内核不再叠一张审批卡;取用不算只读,只读轮里不弹卡。
    assert_eq!(class("credential_list"), Some(ApprovalClass::ReadOnly));
    assert_eq!(class("space_delete"), Some(ApprovalClass::Destructive));
    for name in ["credential_request", "credential_save"] {
        assert_eq!(class(name), Some(ApprovalClass::SafeWrite), "{name}");
    }
    assert_eq!(class("terminal_open"), Some(ApprovalClass::SafeWrite));
    assert_eq!(class("terminal_close"), Some(ApprovalClass::SafeWrite));
    assert_eq!(class("terminal_tabs"), Some(ApprovalClass::ReadOnly));
    assert_eq!(class("terminal_read"), Some(ApprovalClass::ReadOnly));
    assert_eq!(class("terminal_run"), Some(ApprovalClass::Destructive));
    assert_eq!(class("terminal_send_key"), Some(ApprovalClass::Destructive));

    let read_only = ApprovalClass::ReadOnly.annotations();
    assert_eq!(read_only.read_only_hint, Some(true));
    assert_eq!(read_only.open_world_hint, Some(false));
    let safe = ApprovalClass::SafeWrite.annotations();
    assert_eq!(safe.destructive_hint, Some(false));
    assert_eq!(safe.open_world_hint, Some(false));
    assert_eq!(
        ApprovalClass::Destructive.annotations().destructive_hint,
        Some(true)
    );
}

#[test]
fn memory_history_text_lists_changes_oldest_first() {
    let rows = [
        json!({"seq": 3, "op": "add", "id": "f1", "ts": "2026-10-26T15:42:07+08:00",
               "category": "preference", "key": "回复语言", "value": "中文",
               "source": "remember", "lane": "side", "title": "会话管理"}),
        json!({"seq": 9, "op": "update", "id": "f1", "ts": "2026-10-27T09:01:00+08:00",
               "category": "preference", "key": "回复语言", "value": "简体中文",
               "prev": {"key": "回复语言", "value": "中文"}, "prev_seq": 3,
               "source": "panel"}),
    ];
    let events: Vec<ProfileEvent> = rows.iter().filter_map(ProfileEvent::from_json).collect();
    assert_eq!(
        history_text(&events, "回复语言"),
        "「回复语言」的改动记录,从旧到新,共 2 次:\n\
         #3 2026-10-26 15:42 [偏好] 回复语言 新增:中文(侧聊「会话管理」写入)\n\
         #9 2026-10-27 09:01 [偏好] 回复语言 修改:中文 → 简体中文(用户在设置里修改,接 #3)"
    );
    assert_eq!(
        history_text(&[], "不存在的key_zz"),
        "没有「不存在的key_zz」的改动记录。历史从 2026-10-26 起记录,更早的条目只有当前值。"
    );
}

#[tokio::test]
async fn jobs_active_run_survives_edits_and_blocks_deletion() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("jobs.json");
    let run = json!({"id":"9D22CF71-AEF9-4B86-905D-293DA45BC075","status":"running"});
    let fixture = json!([{
        "id":"digest","title":"digest","prompt":"p","space":"daily","lastRun":run,
        "schedule":{"everyMinutes":30,"kind":"interval"}
    }]);
    std::fs::write(&path, fixture.to_string()).unwrap();
    let jobs = IslandJobs::with_store(JobStore::at(path.clone()));
    let caller = side_caller();
    jobs.call("jobs_update", &json!({"id":"digest","scratch":"ok"}), &caller)
        .await
        .unwrap();
    let stored: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(stored[0]["lastRun"], run);
    assert!(jobs.call("jobs_remove", &json!({"id":"digest"}), &caller).await.is_err());
    assert!(JobStore::at(path).remove_space("daily", || panic!("active space")).is_err());
}

#[tokio::test]
async fn jobs_round_trip_with_the_island_file_format() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("jobs.json");
    // 岛上 JSONEncoder 写出的样子(排序键,nil 字段省略)。
    std::fs::write(
        &path,
        r#"[
  {
    "enabled" : false,
    "id" : "proactive-check",
    "lastResult" : "静默",
    "lastRunAt" : "2026-10-23T17:02:48Z",
    "prompt" : "看一眼",
    "schedule" : { "everyMinutes" : 30, "kind" : "interval" },
    "scratch" : "",
    "title" : "主动检查"
  }
]"#,
    )
    .expect("write fixture");
    let jobs = IslandJobs::with_store(JobStore::at(path.clone()));
    let caller = side_caller();

    let listed = jobs
        .call("jobs_list", &json!({}), &caller)
        .await
        .expect("list");
    let rows: serde_json::Value = serde_json::from_str(&listed).expect("json");
    let (session, mut turn) = crate::session::tests::make_session_and_context().await;
    let cfg = Arc::make_mut(&mut turn.config);
    cfg.island_lane = Some("job".into());
    cfg.island_job_id = Some("proactive-check".into());
    let job = Caller::of(&Arc::new(session), &Arc::new(turn), "task");
    for args in [
        json!({"id":"other","scratch":"x"}),
        json!({"id":"proactive-check","scratch":"x","prompt":"changed"}),
        json!({"id":"proactive-check","enabled":true}),
        json!({"id":"proactive-check","scratch":"x","model":"other"}),
    ] {
        assert!(jobs.call("jobs_update", &args, &job).await.is_err());
    }
    assert!(
        jobs.call("jobs_run", &json!({"id":"other"}), &job)
            .await
            .is_err()
    );
    jobs.call(
        "jobs_update",
        &json!({"id":"proactive-check","scratch":"note"}),
        &job,
    )
    .await
    .unwrap();
    assert!(
        jobs.call("jobs_list", &json!({}), &job)
            .await
            .unwrap()
            .contains("note")
    );
    assert_eq!(rows[0]["schedule"], "每 30 分钟");
    assert_eq!(rows[0]["last_run_at"], "2026-10-23T17:02:48Z");

    assert_eq!(
        jobs.call("jobs_remove", &json!({"id": "proactive-check"}), &caller)
            .await,
        Err("内置「主动检查」不能删,用 jobs_update enabled=false 关掉。".to_string())
    );

    let added = jobs
        .call(
            "jobs_add",
            &json!({
                "title": "Daily Report", "prompt": "汇总", "model": "chosen",
                "schedule": {"kind": "daily", "times": ["09:30"]}
            }),
            &caller,
        )
        .await
        .expect("add");
    assert!(added.contains("每天 09:30"), "{added}");

    let saved: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&path).expect("read")).expect("json");
    let new_job = &saved[1];
    assert!(
        new_job["id"]
            .as_str()
            .is_some_and(|id| id.starts_with("daily-report-")),
        "{new_job}"
    );
    assert_eq!(new_job["schedule"]["kind"], "daily");
    assert_eq!(new_job["schedule"]["times"], json!(["09:30"]));
    assert!(
        new_job["scheduleUpdatedAt"].as_str().is_some(),
        "新建任务必须打上 scheduleUpdatedAt: {new_job}"
    );
    assert_eq!(new_job["enabled"], true);
    assert_eq!(new_job["scratch"], "");
    assert_eq!(new_job["createdModel"]["model"], caller.thread);
    assert_eq!(new_job["createdModel"]["baseURL"], "https://example.org");
    assert_eq!(new_job["selectedModel"]["model"], "chosen");
    // 原有条目的字段不丢。
    assert_eq!(saved[0]["lastRunAt"], "2026-10-23T17:02:48Z");

    let id = new_job["id"].as_str().expect("id").to_string();
    jobs.call(
        "jobs_update",
        &json!({
            "id": id, "enabled": false,
            "schedule": {"kind": "interval", "every_minutes": 120}
        }),
        &caller,
    )
    .await
    .expect("update");
    let listed = jobs.call("jobs_list", &json!({}), &caller).await.unwrap();
    let rows: serde_json::Value = serde_json::from_str(&listed).unwrap();
    assert_eq!(rows[1]["model"], "chosen");
    let main = Caller::fixed("main", "main", "主会话");
    let mut edited: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    edited[1]["selectedModel"]["wireApi"] = json!("anthropic");
    edited[1]["selectedModel"]["effort"] = json!("low");
    std::fs::write(&path, edited.to_string()).unwrap();
    jobs.call("jobs_update", &json!({"id": id, "model": "next"}), &main)
        .await
        .unwrap();
    let listed = jobs.call("jobs_list", &json!({}), &main).await.unwrap();
    let rows: serde_json::Value = serde_json::from_str(&listed).unwrap();
    assert_eq!(rows[1]["model"], "next");
    assert_eq!(rows[1]["wire_api"], "anthropic");
    assert_eq!(rows[1]["effort"], "low");
    jobs.call("jobs_update", &json!({"id": id, "model": ""}), &main)
        .await
        .unwrap();
    let listed = jobs.call("jobs_list", &json!({}), &main).await.unwrap();
    let rows: serde_json::Value = serde_json::from_str(&listed).unwrap();
    assert_eq!(rows[1]["model"], caller.thread);
    assert_eq!(rows[1]["effort"], "high");
    assert_eq!(rows[1]["wire_api"], "chat");
    let job = JobStore::at(path)
        .load()
        .into_iter()
        .find(|j| j.id == id)
        .expect("job");
    assert_eq!(
        job.schedule,
        crate::tools::handlers::island_jobs::JobSchedule::Interval { every_minutes: 120 }
    );
    assert!(!job.enabled);
    assert_eq!(job.schedule_label(), "每 2 小时");
}

#[tokio::test]
async fn jobs_diverse_schedules_validation_and_resilience() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("jobs.json");
    let jobs = IslandJobs::with_store(JobStore::at(path.clone()));
    let caller = side_caller();

    // 1. 每周 + 例外约束 + 增量排除日期
    let added = jobs
        .call(
            "jobs_add",
            &json!({
                "title": "工作日晨报",
                "prompt": "汇总日历",
                "schedule": {
                    "kind": "weekly",
                    "weekdays": [1, 2, 3, 4, 5],
                    "times": ["09:00", "18:00"]
                },
                "constraints": {
                    "exclude_dates": ["2026-12-25"]
                }
            }),
            &caller,
        )
        .await
        .expect("add weekly");
    assert!(added.contains("工作日 09:00、18:00"), "{added}");

    // 单次 + 月末 + Cron
    jobs.call(
        "jobs_add",
        &json!({
            "title": "机票提醒",
            "prompt": "看票",
            "schedule": { "kind": "once", "at": "2099-12-05T14:30" },
            "constraints": { "ignore_quiet_hours": true }
        }),
        &caller,
    )
    .await
    .expect("add once");

    jobs.call(
        "jobs_add",
        &json!({
            "title": "月报",
            "prompt": "月结",
            "schedule": { "kind": "monthly", "days": [1, -1], "times": ["18:00"] }
        }),
        &caller,
    )
    .await
    .expect("add monthly");

    jobs.call(
        "jobs_add",
        &json!({
            "title": "Cron巡检",
            "prompt": "巡检",
            "schedule": { "kind": "cron", "expr": "0 9-18/2 * * 1-5" }
        }),
        &caller,
    )
    .await
    .expect("add cron");

    let list_str = jobs
        .call("jobs_list", &json!({}), &caller)
        .await
        .expect("list");
    let list_json: serde_json::Value = serde_json::from_str(&list_str).expect("list json");
    let weekly_id = list_json[0]["id"].as_str().expect("id").to_string();
    assert!(list_json[0].get("next_run_at").is_some());
    assert_eq!(list_json[1]["schedule"], "12/05 14:30 单次");
    assert_eq!(list_json[2]["schedule"], "每月 1 日、最后一天 18:00");
    assert_eq!(list_json[3]["schedule"], "0 9-18/2 * * 1-5");

    // 2. Bug #3: 传错时间或非法参数必须直接报错，绝不悄悄变成仅手动
    for bad in [
        json!({"id": weekly_id, "schedule": {"kind": "daily", "times": ["25:99"]}}),
        json!({"id": weekly_id, "schedule": {"kind": "interval", "every_minutes": 2}}),
        // 旧参数和写错的键不悄悄忽略
        json!({"id": weekly_id, "every_minutes": 0, "daily_at": "10:00"}),
        json!({"id": weekly_id, "constraints": {"exclude_days": ["2026-12-25"]}}),
        json!({"id": weekly_id, "remove_exclude_dates": ["2026-12-26"]}),
        // 把能跑的日子全排除了
        json!({"id": weekly_id, "constraints": {"exclude_weekdays": [1, 2, 3, 4, 5]}}),
    ] {
        assert!(
            jobs.call("jobs_update", &bad, &caller).await.is_err(),
            "{bad}"
        );
    }
    assert!(
        jobs.call(
            "jobs_update",
            &json!({"id": weekly_id, "add_exclude_dates": ["2026-02-30"]}),
            &caller
        )
        .await
        .is_err()
    );
    assert!(
        jobs.call(
            "jobs_update",
            &json!({"id": weekly_id, "add_exclude_dates": ["2026-12-10..2026-12-01"]}),
            &caller
        )
        .await
        .is_err()
    );
    assert!(
        jobs.call(
            "jobs_update",
            &json!({"id": weekly_id, "schedule": {"kind": "cron", "expr": "99 * * * *"}}),
            &caller
        )
        .await
        .is_err()
    );
    // 原任务调度完全没被破坏
    let after_bad = JobStore::at(path.clone()).load();
    assert_eq!(after_bad[0].schedule_label(), "工作日 09:00、18:00");

    // 增量追加与移除排除日期
    jobs.call(
        "jobs_update",
        &json!({
            "id": weekly_id,
            "add_exclude_dates": ["2026-12-31..2027-01-02"],
            "remove_exclude_dates": ["2026-12-25"]
        }),
        &caller,
    )
    .await
    .expect("incremental exclude update");
    let after_inc = JobStore::at(path.clone()).load();
    assert_eq!(
        after_inc[0].constraints.exclude_dates,
        vec!["2026-12-31..2027-01-02".to_string()]
    );

    // 3. Bug #2: 数组中混入无法解析的条目，更新其他任务时必须原样保留
    let mut raw_arr: Vec<serde_json::Value> =
        serde_json::from_slice(&std::fs::read(&path).expect("read")).expect("arr");
    raw_arr.push(json!({"id": "unknown-future", "title": "未来任务", "prompt": "x", "schedule": {"kind": "lunar"}}));
    std::fs::write(&path, serde_json::to_vec_pretty(&raw_arr).expect("vec")).expect("write");

    jobs.call(
        "jobs_update",
        &json!({"id": weekly_id, "title": "工作日早晚报"}),
        &caller,
    )
    .await
    .expect("update with unparseable neighbor");
    let preserved: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&path).expect("read")).expect("json");
    assert!(
        preserved
            .as_array()
            .expect("arr")
            .iter()
            .any(|v| v["id"] == "unknown-future" && v["schedule"]["kind"] == "lunar"),
        "无法解析的条目必须原样保留: {preserved}"
    );

    // 解不开的条目列得出来、改不了、删得掉
    let listed = jobs
        .call("jobs_list", &json!({}), &caller)
        .await
        .expect("list");
    assert!(
        listed.contains("unknown-future") && listed.contains("不会运行"),
        "{listed}"
    );
    let refused = jobs
        .call(
            "jobs_update",
            &json!({"id": "unknown-future", "title": "x"}),
            &caller,
        )
        .await;
    assert!(refused.is_err_and(|e| e.contains("解析不了")));
    jobs.call("jobs_remove", &json!({"id": "unknown-future"}), &caller)
        .await
        .expect("remove broken");

    // 顶层文件损坏时，写操作一律拒绝且文件字节不变
    let broken = "[ { broken";
    std::fs::write(&path, broken).expect("write broken");
    assert!(jobs.call("jobs_list", &json!({}), &caller).await.is_err());
    assert!(
        jobs.call(
            "jobs_add",
            &json!({"title": "新", "prompt": "p", "schedule": {"kind": "interval", "every_minutes": 10}}),
            &caller
        )
        .await
        .is_err()
    );
    assert_eq!(std::fs::read_to_string(&path).expect("read"), broken);
}

#[tokio::test]
async fn research_memory_survives_resume_and_stays_in_its_thread() {
    let dir = tempfile::tempdir().expect("tempdir");
    let open =
        || IslandSessionMemory::with_store(SidechatMemoryStore::at(dir.path().to_path_buf()));
    let research = Caller::fixed("r-1", "research", "复现");
    let note = json!({"notes": ["基线结果"], "thread": "r-2"});
    open()
        .call("session_memory_note", &note, &research)
        .await
        .expect("write");
    let resumed = open();
    let read = resumed
        .call("session_memory_read", &json!({}), &research)
        .await
        .expect("resume");
    assert!(read.contains("基线结果"));
    resumed
        .call(
            "session_memory_organize",
            &json!({"conclusions": ["复现成功"]}),
            &research,
        )
        .await
        .expect("organize");
    assert!(
        open()
            .call("session_memory_read", &json!({}), &research)
            .await
            .expect("read")
            .contains("复现成功")
    );
    for other in [Caller::fixed("r-2", "research", "复现"), side_caller()] {
        assert_eq!(
            resumed
                .call("session_memory_read", &json!({}), &other)
                .await,
            Ok("当前会话还没有会话记忆。".to_string())
        );
    }
    for caller in [
        Caller::fixed("", "research", ""),
        Caller::fixed("j", "job", ""),
    ] {
        assert!(
            resumed
                .call("session_memory_note", &note, &caller)
                .await
                .is_err()
        );
    }
}

#[tokio::test]
async fn session_memory_rejects_main_and_round_trips_for_side() {
    let dir = tempfile::tempdir().expect("tempdir");
    let memory = IslandSessionMemory::with_store(SidechatMemoryStore::at(dir.path().to_path_buf()));
    let main = Caller::fixed("t-main", "main", "主会话");
    assert_eq!(
        memory.call("session_memory_read", &json!({}), &main).await,
        Err("会话记忆需要带线程 ID 的侧聊、科研会话或工单 bot。".to_string())
    );

    let side = side_caller();
    assert_eq!(
        memory.call("session_memory_read", &json!({}), &side).await,
        Ok("当前会话还没有会话记忆。".to_string())
    );
    assert_eq!(
        memory
            .call("session_memory_note", &json!({"notes": ["  "]}), &side)
            .await,
        Err("notes 和 conclusions 至少给一条。".to_string())
    );
    assert_eq!(
        memory
            .call(
                "session_memory_note",
                &json!({"notes": ["查了 xray 日志"], "conclusions": ["链路正常"]}),
                &side,
            )
            .await,
        Ok("已记下。会话记忆现有笔记 1 条、结论 1 条。".to_string())
    );
    let rendered = memory
        .call("session_memory_read", &json!({}), &side)
        .await
        .expect("read");
    assert!(
        rendered.starts_with("# 「查代理」的会话记忆\n\n线程 t-1,更新于 "),
        "{rendered}"
    );
    assert!(
        rendered.contains("## 工作笔记\n\n- 查了 xray 日志("),
        "{rendered}"
    );
    assert!(
        rendered.ends_with("## 对齐总结\n\n还没有整理过。\n"),
        "{rendered}"
    );

    let organized = memory
        .call(
            "session_memory_organize",
            &json!({"notes": ["a"], "conclusions": [], "synced": ["[tool] xray"], "local": [], "open": ["换端口?"]}),
            &side,
        )
        .await;
    assert_eq!(
        organized,
        Ok("会话记忆已整理:笔记 1 条、结论 0 条,对齐总结已写。".to_string())
    );
    let json: serde_json::Value = serde_json::from_slice(
        &std::fs::read(dir.path().join("t-1").join("memory.json")).expect("json"),
    )
    .expect("parse");
    assert_eq!(json["alignment"]["open"], json!(["换端口?"]));
    assert_eq!(json["wrapped_turns"], 0);
    assert!(dir.path().join("t-1").join("memory.md").is_file());
}

#[tokio::test]
async fn wrapup_rewrite_keeps_what_the_live_chat_noted_meanwhile() {
    let dir = tempfile::tempdir().expect("tempdir");
    let memory = IslandSessionMemory::with_store(SidechatMemoryStore::at(dir.path().to_path_buf()));
    let side = Caller::fixed("t-1", "side", "查代理");
    std::fs::create_dir_all(dir.path().join("t-1")).expect("dir");
    std::fs::write(
        dir.path().join("t-1").join("memory.json"),
        json!({
            "thread": "t-1", "title": "查代理", "updated_at": "", "alignment": null, "wrapped_turns": 0,
            "notes": [{"text": "旧笔记", "at": "2026-12-01T13:00:00+08:00"},
                      {"text": "整理期间记的", "at": "2026-12-01T13:47:30+08:00"}],
            "conclusions": [],
        })
        .to_string(),
    )
    .expect("write");
    let mut fork = side.clone();
    fork.wrapup = Some(WrapupFork {
        thread: "t-1".to_string(),
        title: "查代理".to_string(),
        since: "2026-12-01T13:46:55+08:00".to_string(),
    });
    let args = json!({"notes": ["整理后"], "conclusions": [], "synced": [], "local": [], "open": []});
    // 同一个分身整理两次:第一次写的被第二次替换,不当成原侧聊新记的。
    let draft = json!({"notes": ["初稿"], "conclusions": [], "synced": [], "local": [], "open": []});
    for args in [&draft, &args] {
        memory
            .call("session_memory_organize", args, &fork)
            .await
            .expect("organize");
    }
    let json: serde_json::Value = serde_json::from_slice(
        &std::fs::read(dir.path().join("t-1").join("memory.json")).expect("json"),
    )
    .expect("parse");
    let notes: Vec<&str> = json["notes"]
        .as_array()
        .expect("notes")
        .iter()
        .filter_map(|n| n["text"].as_str())
        .collect();
    assert_eq!(notes, ["整理后", "整理期间记的"]);
}

#[tokio::test]
async fn forwarded_tools_fail_cleanly_without_an_island() {
    let caller = side_caller();
    let result = island_forwarded::IslandForwarded
        .call("list_sidechats", &json!({}), &caller)
        .await;
    assert_eq!(result, Err(NO_ISLAND.to_string()));
}

#[tokio::test]
async fn bots_keep_their_own_session_memory() {
    let dir = tempfile::tempdir().expect("tempdir");
    let memory = IslandSessionMemory::with_store(SidechatMemoryStore::at(dir.path().to_path_buf()));
    let bot = Caller::fixed("t-bot", "bot", "查代理");
    assert_eq!(
        memory
            .call("session_memory_note", &json!({"notes": ["开工"]}), &bot)
            .await,
        Ok("已记下。会话记忆现有笔记 1 条、结论 0 条。".to_string())
    );
}

/// 与岛上 `JobScheduleTests` 共用的用例:两侧的校验与推算必须一致。
#[test]
fn jobs_follow_the_cases_shared_with_the_island() {
    let cases: serde_json::Value =
        serde_json::from_str(include_str!("island_specs/jobs_cases.json")).expect("cases");
    let local = |text: &str| {
        chrono::NaiveDateTime::parse_from_str(text, "%Y-%m-%dT%H:%M")
            .expect("time")
            .and_local_timezone(chrono::Local)
            .single()
            .expect("local")
    };
    let job = |case: &serde_json::Value| {
        let mut raw = json!({"id": "c", "title": "c", "prompt": "p", "schedule": case["schedule"]});
        if let Some(constraints) = case.get("constraints") {
            raw["constraints"] = constraints.clone();
        }
        serde_json::from_value::<crate::tools::handlers::island_jobs::ScheduledJob>(raw)
    };
    for case in cases["valid"].as_array().expect("valid") {
        assert_eq!(job(case).is_ok(), case["ok"] == true, "{}", case["name"]);
    }
    for case in cases["label"].as_array().expect("label") {
        assert_eq!(case["label"], job(case).expect("job").schedule_label());
    }
    for case in cases["next"].as_array().expect("next") {
        let next = job(case)
            .expect("job")
            .next_fire_local(local(case["after"].as_str().expect("after")))
            .map(|t| t.format("%Y-%m-%dT%H:%M").to_string());
        assert_eq!(next.as_deref(), case["next"].as_str(), "{}", case["name"]);
    }
}

#[tokio::test]
async fn jobs_constraints_hold_for_every_schedule_and_once_can_restart() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("jobs.json");
    let jobs = IslandJobs::with_store(JobStore::at(path.clone()));
    let caller = side_caller();
    let add = |schedule: serde_json::Value, constraints: serde_json::Value| json!({"title": "t", "prompt": "p", "schedule": schedule, "constraints": constraints});

    for bad in [
        add(json!({"kind": "once", "at": "2020-12-01T09:00"}), json!({})),
        add(
            json!({"kind": "once", "at": "2099-12-20T09:00"}),
            json!({"exclude_dates": ["2099-12-20"]}),
        ),
        add(
            json!({"kind": "daily", "times": ["09:00"]}),
            json!({"end_date": "9999-12-31"}),
        ),
        add(json!({"kind": "cron", "expr": "* * * * *"}), json!({})),
        json!({"title": "t", "prompt": "p", "every_minutes": 30}),
    ] {
        assert!(jobs.call("jobs_add", &bad, &caller).await.is_err(), "{bad}");
    }
    assert!(JobStore::at(path.clone()).load().is_empty());

    for schedule in [
        json!({"kind": "daily", "times": ["09:00"]}),
        json!({"kind": "cron", "expr": "0 9 * * *"}),
    ] {
        jobs.call(
            "jobs_add",
            &add(schedule, json!({"exclude_weekdays": [6, 7]})),
            &caller,
        )
        .await
        .expect("add");
    }
    let saved = JobStore::at(path.clone()).load();
    assert!(
        saved
            .iter()
            .all(|j| j.constraints.exclude_weekdays == vec![6, 7])
    );

    // 换成仅手动再换回来,条件还在;列出来的规则能原样传回去
    let id = saved[0].id.clone();
    let update = |args: serde_json::Value| {
        let mut args = args;
        args["id"] = json!(id);
        args
    };
    jobs.call(
        "jobs_update",
        &update(json!({"schedule": {"kind": "manual"}})),
        &caller,
    )
    .await
    .expect("manual");
    jobs.call(
        "jobs_update",
        &update(json!({"schedule": {"kind": "interval", "every_minutes": 30}})),
        &caller,
    )
    .await
    .expect("interval");
    let listed: serde_json::Value = serde_json::from_str(
        &jobs
            .call("jobs_list", &json!({}), &caller)
            .await
            .expect("list"),
    )
    .expect("json");
    assert_eq!(listed[0]["constraints"]["exclude_weekdays"], json!([6, 7]));
    jobs.call(
        "jobs_update",
        &update(json!({
            "schedule": listed[0]["schedule_spec"],
            "constraints": listed[0]["constraints"]
        })),
        &caller,
    )
    .await
    .expect("round trip");

    // 跑完的单次任务:光启用不行,给新时刻或换节奏就恢复
    let mut raw: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&path).expect("read")).expect("json");
    let spent = |raw: &mut serde_json::Value| {
        raw[0]["schedule"] = json!({"kind": "once", "at": "2020-01-01T09:00"});
        raw[0]["completedAt"] = json!("2020-01-01T01:00:00Z");
        raw[0]["enabled"] = json!(false);
    };
    for (schedule, label) in [
        (
            json!({"kind": "once", "at": "2099-12-21T09:00"}),
            "12/21 09:00 单次",
        ),
        (json!({"kind": "daily", "times": ["09:00"]}), "每天 09:00"),
    ] {
        spent(&mut raw);
        std::fs::write(&path, raw.to_string()).expect("write");
        assert!(
            jobs.call("jobs_update", &update(json!({"enabled": true})), &caller)
                .await
                .is_err()
        );
        jobs.call("jobs_update", &update(json!({"title": "只改名"})), &caller)
            .await
            .expect("rename");
        assert!(!JobStore::at(path.clone()).load()[0].enabled);
        jobs.call(
            "jobs_update",
            &update(json!({"schedule": schedule})),
            &caller,
        )
        .await
        .expect("restart");
        let job = JobStore::at(path.clone()).load().remove(0);
        assert!(job.enabled && job.completed_at.is_none());
        assert_eq!(job.schedule_label(), label);
    }
}
