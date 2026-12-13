//! 长期记忆与知识库状态:remember、recall、memory_history、wiki_status、wiki_withdraw。
//! 后端仍是 tools/evolve 的 profile.py、recall.py 与 tools/wiki 的 wk_run.py。

use serde_json::Value as JsonValue;
use serde_json::json;

use super::island_common::Args;
use super::island_common::Caller;
use super::island_common::IslandGroup;
use super::island_common::IslandResult;
use super::island_common::run_python;

pub(crate) const SPECS: &str = include_str!("island_specs/memory.json");

pub(crate) struct IslandMemory;

#[async_trait::async_trait]
impl IslandGroup for IslandMemory {
    async fn call(&self, name: &str, args: &JsonValue, caller: &Caller) -> IslandResult {
        let a = Args(args);
        match name {
            "remember" => remember(&a, caller).await,
            "recall" => recall(&a).await,
            "memory_history" => memory_history(&a).await,
            "wiki_status" => wiki_status(&a).await,
            "wiki_withdraw" => wiki_withdraw(&a, caller).await,
            _ => Err(format!("未知工具：{name}")),
        }
    }
}

async fn remember(a: &Args<'_>, caller: &Caller) -> IslandResult {
    let (Some(category), Some(key), Some(value)) =
        (a.str("category"), a.str("key"), a.str("value"))
    else {
        return Err("category / key / value 不能为空。".to_string());
    };
    let mut payload = json!({ "category": category, "key": key, "value": value });
    // 后台自动化轮没有会话角色:与岛上原先一样不带来源。
    if !caller.lane.is_empty() {
        payload["thread"] = json!(caller.thread);
        payload["lane"] = json!(match caller.lane.as_str() {
            "main" => "main",
            "bot" => "bot",
            "job" => "job",
            // 分身写的,原侧聊自己没见过:单列一类,它下一轮的增量同步才不会当成自己写的跳过。
            _ if caller.wrapup.is_some() => "wrapup",
            _ => "side",
        });
        payload["title"] = json!(caller.title().await);
    }
    match run_python("evolve/profile.py", &["remember".to_string()], Some(&payload)).await {
        Some(_) => Ok(format!(
            "已记住:[{category}] {key} — {value}。其他会话下一轮就会收到这条变化;embedding 在线时本会话内也可 recall。"
        )),
        None => Err("记忆失败:**身份(identity)不经此工具**(由对话自动学习);其余 category 需为 preference/communication/context/tool/decision/person 之一;或命中敏感信息过滤。".to_string()),
    }
}

async fn recall(a: &Args<'_>) -> IslandResult {
    let Some(query) = a.str("query") else {
        return Err("query 不能为空。".to_string());
    };
    let k = a.int("k").unwrap_or(5);
    let argv = vec![
        "--query".to_string(),
        query,
        "--k".to_string(),
        k.to_string(),
    ];
    run_python("evolve/recall.py", &argv, None)
        .await
        .ok_or_else(|| {
            "召回失败:本地 embedding 服务可能未启动(设置 ▸ 模型 ▸ Embedding 个人向量库)。"
                .to_string()
        })
}

async fn memory_history(a: &Args<'_>) -> IslandResult {
    let Some(query) = a.str("query") else {
        return Err("query 不能为空(传记忆的 key 或 id)。".to_string());
    };
    let argv = vec!["--history".to_string(), query.clone()];
    let rows = run_python("evolve/profile.py", &argv, None)
        .await
        .and_then(|out| serde_json::from_str::<Vec<JsonValue>>(&out).ok())
        .ok_or_else(|| "读不到记忆历史。".to_string())?;
    let events: Vec<ProfileEvent> = rows.iter().filter_map(ProfileEvent::from_json).collect();
    Ok(history_text(&events, &query))
}

async fn wiki_status(a: &Args<'_>) -> IslandResult {
    let Some(id) = a.str("id") else {
        return Err("id 不能为空。".to_string());
    };
    let argv = vec!["history".to_string(), "--id".to_string(), id.clone()];
    run_python("wiki/wk_run.py", &argv, None)
        .await
        .ok_or_else(|| {
            format!("没有找到投稿 {id} 的处理记录:编号以知识库通知里给的为准(知识库也可能未启用)。")
        })
}

/// 用户在会话里说不要了:撤下一条暂扣的投稿(`wk_run.py reject`,记成「用户没有批准」),首页那条随事件流消失。
async fn wiki_withdraw(a: &Args<'_>, caller: &Caller) -> IslandResult {
    // 要用户在场明说不要才撤:工单 bot、定时任务与后台轮没有用户在对面
    if !matches!(caller.lane.as_str(), "main" | "side") {
        return Err("只有主会话和侧聊能撤下投稿:要用户在会话里明说不要这条才行。".to_string());
    }
    let (Some(id), Some(reason)) = (a.str("id"), a.str("reason")) else {
        return Err("id 与 reason 都不能为空。".to_string());
    };
    let argv = vec![
        "reject".to_string(),
        id.clone(),
        "--reason".to_string(),
        format!("用户在会话里说不要了：{reason}"),
    ];
    let out = run_python("wiki/wk_run.py", &argv, None)
        .await
        .ok_or_else(|| "知识库没有响应(可能未启用)。".to_string())?;
    let ok = serde_json::from_str::<JsonValue>(&out)
        .ok()
        .and_then(|v| v.get("ok").and_then(JsonValue::as_bool))
        .unwrap_or(false);
    if ok {
        Ok(format!("已撤下投稿 {id},首页「等你处理」里的那条随之消失。"))
    } else {
        Err(format!(
            "投稿 {id} 不在暂扣的投稿里:可能已被用户收录或撤下,先用 wiki_status 查。"
        ))
    }
}

/// 画像历史的一条事件(`profile-history.jsonl` 的一行)。字段与岛上的 `ProfileEvent` 一致。
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ProfileEvent {
    pub(crate) seq: i64,
    pub(crate) ts: String,
    pub(crate) op: String,
    pub(crate) category: String,
    pub(crate) key: String,
    pub(crate) value: String,
    pub(crate) prev_key: Option<String>,
    pub(crate) prev_value: Option<String>,
    pub(crate) prev_seq: Option<i64>,
    pub(crate) source: String,
    pub(crate) lane: Option<String>,
    pub(crate) title: Option<String>,
    pub(crate) merged_into: Option<String>,
}

impl ProfileEvent {
    pub(crate) fn from_json(o: &JsonValue) -> Option<Self> {
        let seq = o.get("seq")?.as_i64()?;
        let op = o.get("op")?.as_str()?.to_string();
        o.get("id")?.as_str()?;
        let s = |k: &str| o.get(k).and_then(JsonValue::as_str).map(str::to_string);
        let prev = o.get("prev");
        let ps = |k: &str| {
            prev.and_then(|p| p.get(k))
                .and_then(JsonValue::as_str)
                .map(str::to_string)
        };
        Some(Self {
            seq,
            ts: s("ts").unwrap_or_default(),
            op,
            category: s("category").unwrap_or_default(),
            key: s("key").unwrap_or_default(),
            value: s("value").unwrap_or_default(),
            prev_key: ps("key"),
            prev_value: ps("value"),
            prev_seq: o.get("prev_seq").and_then(JsonValue::as_i64),
            source: s("source").unwrap_or_default(),
            lane: s("lane"),
            title: s("title"),
            merged_into: s("merged_into"),
        })
    }
}

pub(crate) fn history_text(events: &[ProfileEvent], query: &str) -> String {
    if events.is_empty() {
        return format!(
            "没有「{query}」的改动记录。历史从 2026-10-26 起记录,更早的条目只有当前值。"
        );
    }
    let mut lines = vec![format!(
        "「{query}」的改动记录,从旧到新,共 {} 次:",
        events.len()
    )];
    for e in events {
        let head = format!(
            "#{} {} [{}] {}",
            e.seq,
            short_time(&e.ts, true),
            category_label(&e.category),
            e.key
        );
        let what = match e.op.as_str() {
            "add" => format!("新增:{}", e.value),
            "update" => {
                let mut w = format!(
                    "修改:{} → {}",
                    e.prev_value.clone().unwrap_or_default(),
                    e.value
                );
                if let Some(pk) = &e.prev_key
                    && pk != &e.key
                {
                    w.push_str(&format!("(原名「{pk}」)"));
                }
                w
            }
            "delete" => format!(
                "删除:{}{}",
                e.value,
                e.merged_into
                    .as_ref()
                    .map(|m| format!("(并入 {m})"))
                    .unwrap_or_default()
            ),
            other => other.to_string(),
        };
        let chain = e.prev_seq.map(|s| format!(",接 #{s}")).unwrap_or_default();
        lines.push(format!("{head} {what}({}{chain})", origin_label(e)));
    }
    lines.join("\n")
}

fn category_label(category: &str) -> &'static str {
    match category {
        "identity" => "身份",
        "preference" => "偏好",
        "communication" => "沟通",
        "context" => "在做",
        "tool" => "常用",
        "decision" => "决定",
        "person" => "人物",
        _ => "其他",
    }
}

fn origin_label(e: &ProfileEvent) -> String {
    match e.source.as_str() {
        "panel" => if e.op == "delete" {
            "用户在设置里删除"
        } else {
            "用户在设置里修改"
        }
        .to_string(),
        "distill" => "后台从对话里学到".to_string(),
        "consolidate" => "合并重复条目".to_string(),
        _ => match e.lane.as_deref() {
            Some("main") => "主会话写入".to_string(),
            Some("side") => match e.title.as_deref() {
                Some(t) if !t.is_empty() => format!("侧聊「{t}」写入"),
                _ => "侧聊写入".to_string(),
            },
            Some("wrapup") => match e.title.as_deref() {
                Some(t) if !t.is_empty() => format!("侧聊「{t}」收尾整理写入"),
                _ => "侧聊收尾整理写入".to_string(),
            },
            // 旧记录里这一类来源记作 worker。
            Some("bot" | "worker") => match e.title.as_deref() {
                Some(t) if !t.is_empty() => format!("工单「{t}」写入"),
                _ => "工单写入".to_string(),
            },
            Some("job") => match e.title.as_deref() {
                Some(t) if !t.is_empty() => format!("定时任务「{t}」写入"),
                _ => "定时任务写入".to_string(),
            },
            _ => "写入".to_string(),
        },
    }
}

/// `2026-10-26T15:42:07+08:00` → `10-26 15:42`(with_year 时带年份)。按字符切,与岛上一致。
pub(crate) fn short_time(ts: &str, with_year: bool) -> String {
    let chars: Vec<char> = ts.chars().collect();
    if chars.len() < 16 {
        return ts.to_string();
    }
    let date: String = chars[..10].iter().collect();
    let time: String = chars[11..16].iter().collect();
    let date = if with_year {
        date
    } else {
        date.chars().skip(5).collect()
    };
    format!("{date} {time}")
}
