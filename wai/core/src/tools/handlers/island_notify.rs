//! 通知轮里对用户开口的 tell_user。岛发起的轮(通知、定时任务)正文不上屏,模型要对用户说话只有这一条路。
//! 内核只回执,不转发岛:岛从这次调用的条目里取 `text` 显示,定时任务的由岛交给主会话。

use serde_json::Value as JsonValue;

use super::island_common::Caller;
use super::island_common::IslandGroup;
use super::island_common::IslandResult;

pub(crate) const SPECS: &str = include_str!("island_specs/notify.json");

pub(crate) struct IslandNotify;

#[async_trait::async_trait]
impl IslandGroup for IslandNotify {
    async fn call(&self, name: &str, args: &JsonValue, caller: &Caller) -> IslandResult {
        if name != "tell_user" {
            return Err(format!("未知工具 {name}"));
        }
        let text = args
            .get("text")
            .and_then(JsonValue::as_str)
            .map(str::trim)
            .unwrap_or_default();
        if text.is_empty() {
            return Err("text 不能为空。".to_string());
        }
        Ok(if caller.lane == "job" {
            "已记下这次的结果。".to_string()
        } else {
            "已显示给用户。".to_string()
        })
    }
}
