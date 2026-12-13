//! 技能沉淀:teach_mode、save_skill、note_skill_run、skill_revise。
//! 写盘仍由 tools/skysight/teach.py 负责(save / revise 子命令,stdin 喂 JSON)。

use std::io::Write;

use serde_json::Value as JsonValue;
use serde_json::json;

use super::island_common::Args;
use super::island_common::Caller;
use super::island_common::IslandGroup;
use super::island_common::IslandResult;
use super::island_common::run_python;
use super::island_common::wai_home;

pub(crate) const SPECS: &str = include_str!("island_specs/skills.json");

pub(crate) struct IslandSkills;

#[async_trait::async_trait]
impl IslandGroup for IslandSkills {
    async fn call(&self, name: &str, args: &JsonValue, _caller: &Caller) -> IslandResult {
        let a = Args(args);
        match name {
            "teach_mode" => Ok(teach_mode(&a)),
            "save_skill" => save_skill(&a).await,
            "note_skill_run" => note_skill_run(&a),
            "skill_revise" => skill_revise(&a).await,
            _ => Err(format!("未知工具：{name}")),
        }
    }
}

/// 不开录:演示录制只能由用户手动跑 /teach 启动,这里只把启动方式转达给用户。
pub(crate) fn teach_mode(a: &Args<'_>) -> String {
    let hint = match a.str("goal") {
        Some(goal) => format!("/teach {goal}"),
        None => "/teach".to_string(),
    };
    format!(
        "演示录制需要用户手动启动。请告诉用户:在输入框输入 `{hint}` 即可开始(也可在「/」指令面板里选「教我做」)。开始后前台会弹出一个录制胶囊,用户亲手操作一遍,做完点胶囊上的「完成」结束、🗑 丢弃。期间你只在旁边看,不要尝试自己操作或调用别的工具。"
    )
}

async fn teach(subcommand: &str, payload: &JsonValue) -> Option<String> {
    run_python(
        "skysight/teach.py",
        &[subcommand.to_string()],
        Some(payload),
    )
    .await
}

async fn save_skill(a: &Args<'_>) -> IslandResult {
    let (Some(title), Some(body)) = (a.str("title"), a.raw_str("body").filter(|b| !b.is_empty()))
    else {
        return Err("title / body 不能为空。".to_string());
    };
    let payload = json!({
        "slug": a.raw_str("slug").unwrap_or_default(),
        "title": title,
        "description": a.str("description").unwrap_or_default(),
        "body": body,
        "source": a.raw_str("source").filter(|s| !s.is_empty()).unwrap_or_else(|| "teach".to_string()),
    });
    let slug = teach("save", &payload)
        .await
        .ok_or_else(|| "保存 Computer Playbook 草稿失败(teach.py save 出错)。".to_string())?;
    Ok(format!(
        "已把 Computer Playbook 草稿「{title}」({slug}) 存好。用户可在 设置 ▸ Computer Use 中查看并采纳。"
    ))
}

/// 归因:登记「这一轮在跑哪条采纳的技能」→ `~/.wai/evolve/skills/runs.jsonl`,供 skill_score 强归因。
fn note_skill_run(a: &Args<'_>) -> IslandResult {
    let Some(slug) = a.str("slug") else {
        return Err("slug 不能为空。".to_string());
    };
    append_skill_run(&slug);
    Ok(format!("已登记本轮执行 Computer Playbook「{slug}」。"))
}

/// 纯追加一行 JSON,吞掉所有错误:登记绝不能反过来弄坏执行。
fn append_skill_run(slug: &str) {
    let dir = wai_core_skills::learned_data_dir(&wai_home(), "skills");
    let _ = std::fs::create_dir_all(&dir);
    let row = json!({
        "slug": slug,
        "ts": chrono::Utc::now().format("%Y-%m-%dT%H:%M:%SZ").to_string(),
    });
    let Ok(mut line) = serde_json::to_vec(&row) else {
        return;
    };
    line.push(b'\n');
    if let Ok(mut file) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(dir.join("runs.jsonl"))
    {
        let _ = file.write_all(&line);
    }
}

async fn skill_revise(a: &Args<'_>) -> IslandResult {
    let slug = a.str("slug");
    let body = a.raw_str("body").filter(|b| !b.trim().is_empty());
    let (Some(slug), Some(body)) = (slug, body) else {
        return Err("slug / body 不能为空。".to_string());
    };
    let payload = json!({
        "slug": slug,
        "body": body,
        "improvement": a.str("reason").unwrap_or_default(),
    });
    let out = teach("revise", &payload).await.ok_or_else(|| {
        format!(
            "没改成「{slug}」:它不是 WAI 自己沉淀的技能,或者正文不合规(要有 ## 步骤 与 ## 验证 两段、代码围栏闭合)。"
        )
    })?;
    let version = serde_json::from_str::<JsonValue>(&out)
        .ok()
        .and_then(|v| v.get("version").and_then(JsonValue::as_i64));
    Ok(format!(
        "已修订技能「{slug}」{},旧版存在 .history。下一轮起生效。",
        version.map(|v| format!("到第 {v} 版")).unwrap_or_default()
    ))
}
