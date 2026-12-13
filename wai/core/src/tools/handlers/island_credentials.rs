//! 凭证存储:credential_list / credential_request / credential_save。密码与 Key 在岛的钥匙串里,
//! 取用与保存都要岛在调用方会话里弹卡问用户,所以执行经 `island/tool/call` 交给岛。
//! 取用的结果不直接交给模型:内核把密码与 Key 的原文登记进本线程的凭证库,换成占位符再交出去
//! (见 `tools::credential_vault`)。

use serde_json::Value as JsonValue;

use super::island_common::Caller;
use super::island_common::IslandGroup;
use super::island_common::IslandResult;
use crate::tools::credential_vault;

pub(crate) const SPECS: &str = include_str!("island_specs/credentials.json");

pub(crate) struct IslandCredentials;

#[async_trait::async_trait]
impl IslandGroup for IslandCredentials {
    async fn call(&self, name: &str, args: &JsonValue, caller: &Caller) -> IslandResult {
        let text = caller.forward(name, args).await?;
        if name == "credential_request" {
            return Ok(credential_vault::accept_handover(&caller.thread, &text));
        }
        Ok(text)
    }
}
