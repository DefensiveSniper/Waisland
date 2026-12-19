//! 要岛执行的岛内工具:侧聊查阅(list_sidechats、read_sidechat)、主会话的工单工具与 bot 的汇报工具。
//! 开着的侧聊、工单与 bot 进程都在岛的内存里,内核只出定义、审批与条目,执行经 `island/tool/call` 交给岛。
//! 凭证存储也经岛执行,但内核要接住取用结果换成占位符,另在 `island_credentials`。

use serde_json::Value as JsonValue;

use super::island_common::Caller;
use super::island_common::IslandGroup;
use super::island_common::IslandResult;

pub(crate) struct IslandForwarded;

#[async_trait::async_trait]
impl IslandGroup for IslandForwarded {
    async fn call(&self, name: &str, args: &JsonValue, caller: &Caller) -> IslandResult {
        caller.forward(name, args).await
    }
}
