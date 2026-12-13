//! 要岛执行的岛内工具:侧聊查阅(list_sidechats、read_sidechat)、主会话的工单工具与 bot 的汇报工具。
//! 开着的侧聊、工单与 bot 进程都在岛的内存里,内核只出定义、审批与条目,执行经 `island/tool/call` 交给岛。
//! 凭证存储也经岛执行,但内核要接住取用结果换成占位符,另在 `island_credentials`。

use serde_json::Value as JsonValue;

use super::island_common::Caller;
use super::island_common::IslandGroup;
use super::island_common::IslandResult;

pub(crate) const SIDECHAT_SPECS: &str = include_str!("island_specs/sidechats.json");
pub(crate) const TICKET_SPECS: &str = include_str!("island_specs/tickets.json");
pub(crate) const BOT_SPECS: &str = include_str!("island_specs/bot.json");
/// 内置浏览器:标签与 Chromium 都在岛的主窗口里。browser_fill 的凭证占位符由 credential_vault 换值并附上网站名单。
pub(crate) const BROWSER_SPECS: &str = include_str!("island_specs/browser.json");
/// 内置终端:主窗口右侧面板里的交互式 shell 标签(只对主会话与侧聊开放)。
pub(crate) const TERMINAL_SPECS: &str = include_str!("island_specs/terminal.json");

pub(crate) struct IslandForwarded;

#[async_trait::async_trait]
impl IslandGroup for IslandForwarded {
    async fn call(&self, name: &str, args: &JsonValue, caller: &Caller) -> IslandResult {
        caller.forward(name, args).await
    }
}
