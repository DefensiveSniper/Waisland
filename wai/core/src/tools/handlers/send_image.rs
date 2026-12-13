use serde::Deserialize;
use wai_protocol::items::ImageViewItem;
use wai_protocol::items::TurnItem;
use wai_protocol::models::FunctionCallOutputPayload;
use wai_protocol::models::ResponseInputItem;

use crate::function_tool::FunctionCallError;
use crate::tools::context::ToolInvocation;
use crate::tools::context::ToolOutput;
use crate::tools::context::ToolPayload;
use crate::tools::context::boxed_tool_output;
use crate::tools::handlers::parse_arguments;
use crate::tools::handlers::resolve_tool_environment;
use crate::tools::handlers::send_image_spec::SEND_IMAGE_TOOL_NAME;
use crate::tools::handlers::send_image_spec::SendImageToolOptions;
use crate::tools::handlers::send_image_spec::create_send_image_tool;
use crate::tools::registry::CoreToolRuntime;
use crate::tools::registry::ToolExecutor;
use wai_tools::ToolName;
use wai_tools::ToolSpec;

/// send_image:wai 主动向用户发送本地图片的工具。
///
/// 与 view_image 的本质区别(这是"用户消息发图"模式 fork 到 wai 侧的对应物):
/// - 不要求模型支持图片输入(view_image 在纯文本模型上直接拒绝);
/// - 不读取/编码图片内容,不把 base64 注入模型上下文,零 token 开销;
/// - 只 emit `TurnItem::ImageView`(携带本地绝对路径),由 app-server 转成
///   `item/started`/`item/completed` 通知,waisland 据此在聊天气泡内联渲染图片 ——
///   与用户发图一样,传递的是本地路径,UI 直接从磁盘读取显示。
pub struct SendImageHandler {
    options: SendImageToolOptions,
}

impl Default for SendImageHandler {
    fn default() -> Self {
        Self {
            options: SendImageToolOptions {
                include_environment_id: false,
            },
        }
    }
}

impl SendImageHandler {
    pub(crate) fn new(options: SendImageToolOptions) -> Self {
        Self { options }
    }
}

/// 允许发送的图片扩展名 —— 与 waisland UI 侧 `Attachment.isImage`
/// (app-desktop/Waisland/Model/IslandViewModel.swift)使用同一集合,
/// 保证发出去的文件 UI 一定按图片渲染(NSImage 可解码)。
const SENDABLE_IMAGE_EXTENSIONS: [&str; 10] = [
    "png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "tiff", "tif", "bmp",
];

const IMAGE_SENT_MESSAGE: &str =
    "Image sent: it is now rendered inline for the user in the chat UI.";

#[derive(Deserialize)]
struct SendImageArgs {
    path: String,
    #[serde(default)]
    environment_id: Option<String>,
}

#[async_trait::async_trait]
impl ToolExecutor<ToolInvocation> for SendImageHandler {
    fn tool_name(&self) -> ToolName {
        ToolName::plain(SEND_IMAGE_TOOL_NAME)
    }

    fn spec(&self) -> ToolSpec {
        create_send_image_tool(self.options)
    }

    fn supports_parallel_tool_calls(&self) -> bool {
        true
    }

    /// 核心流程:解析路径 → 沙箱内校验文件存在且是受支持的图片
    /// → emit ImageView item(started+completed)→ 返回纯文本成功结果给模型。
    async fn handle(
        &self,
        invocation: ToolInvocation,
    ) -> Result<Box<dyn crate::tools::context::ToolOutput>, FunctionCallError> {
        let ToolInvocation {
            session,
            turn,
            payload,
            call_id,
            ..
        } = invocation;

        let arguments = match payload {
            ToolPayload::Function { arguments } => arguments,
            _ => {
                return Err(FunctionCallError::RespondToModel(
                    "send_image handler received unsupported payload".to_string(),
                ));
            }
        };

        let SendImageArgs {
            path,
            environment_id,
        } = parse_arguments(&arguments)?;

        let Some(turn_environment) =
            resolve_tool_environment(turn.as_ref(), environment_id.as_deref())?
        else {
            return Err(FunctionCallError::RespondToModel(
                "send_image is unavailable in this session".to_string(),
            ));
        };
        let cwd = turn_environment.cwd.clone();
        let abs_path = cwd.join(path);

        // 扩展名白名单:挡住模型把任意文件(pdf/二进制等)当图片发给 UI。
        let extension = abs_path
            .extension()
            .and_then(|ext| ext.to_str())
            .map(str::to_ascii_lowercase)
            .unwrap_or_default();
        if !SENDABLE_IMAGE_EXTENSIONS.contains(&extension.as_str()) {
            return Err(FunctionCallError::RespondToModel(format!(
                "`{}` does not look like a sendable image; supported extensions: {}",
                abs_path.display(),
                SENDABLE_IMAGE_EXTENSIONS.join(", ")
            )));
        }

        // 与 view_image 相同的沙箱化文件系统校验,确认文件真实存在。
        let sandbox = turn.file_system_sandbox_context(/*additional_permissions*/ None, &cwd);
        let fs = turn_environment.environment.get_filesystem();
        let metadata = fs
            .get_metadata(&abs_path, Some(&sandbox))
            .await
            .map_err(|error| {
                FunctionCallError::RespondToModel(format!(
                    "unable to locate image at `{}`: {error}",
                    abs_path.display()
                ))
            })?;
        if !metadata.is_file {
            return Err(FunctionCallError::RespondToModel(format!(
                "image path `{}` is not a file",
                abs_path.display()
            )));
        }

        // 复用 ImageView item:app-server 已会把它映射为
        // `item/completed { type: "imageView", path }`,waisland 端据此渲染。
        let item = TurnItem::ImageView(ImageViewItem {
            id: call_id,
            path: abs_path,
        });
        session.emit_turn_item_started(turn.as_ref(), &item).await;
        session.emit_turn_item_completed(turn.as_ref(), item).await;

        Ok(boxed_tool_output(SendImageOutput))
    }
}

impl CoreToolRuntime for SendImageHandler {}

/// 返回给模型的结果是纯文本(不含图片数据),保证零上下文开销。
pub struct SendImageOutput;

impl ToolOutput for SendImageOutput {
    fn success_for_logging(&self) -> bool {
        true
    }

    fn to_response_item(&self, call_id: &str, _payload: &ToolPayload) -> ResponseInputItem {
        let mut output = FunctionCallOutputPayload::from_text(IMAGE_SENT_MESSAGE.to_string());
        output.success = Some(true);

        ResponseInputItem::FunctionCallOutput {
            call_id: call_id.to_string(),
            output,
        }
    }

    fn code_mode_result(&self, _payload: &ToolPayload) -> serde_json::Value {
        serde_json::json!({ "sent": true })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::session::tests::make_session_and_context;
    use crate::tools::context::ToolCallSource;
    use crate::tools::context::ToolInvocation;
    use crate::turn_diff_tracker::TurnDiffTracker;
    use serde_json::json;
    use std::sync::Arc;
    use tokio::sync::Mutex;

    #[tokio::test]
    async fn handle_rejects_non_image_extension() {
        let (session, turn) = make_session_and_context().await;

        let result = SendImageHandler::default()
            .handle(ToolInvocation {
                session: Arc::new(session),
                turn: Arc::new(turn),
                cancellation_token: tokio_util::sync::CancellationToken::new(),
                tracker: Arc::new(Mutex::new(TurnDiffTracker::new())),
                call_id: "call-send-image".to_string(),
                tool_name: wai_tools::ToolName::plain(SEND_IMAGE_TOOL_NAME),
                source: ToolCallSource::Direct,
                payload: ToolPayload::Function {
                    arguments: json!({ "path": "report.pdf" }).to_string(),
                },
            })
            .await;

        let Err(FunctionCallError::RespondToModel(message)) = result else {
            panic!("expected unsupported extension error");
        };
        assert!(
            message.contains("does not look like a sendable image"),
            "{message}"
        );
    }

    #[tokio::test]
    async fn handle_rejects_missing_file() {
        let (session, mut turn) = make_session_and_context().await;
        turn.permission_profile = wai_protocol::models::PermissionProfile::Disabled;

        let result = SendImageHandler::default()
            .handle(ToolInvocation {
                session: Arc::new(session),
                turn: Arc::new(turn),
                cancellation_token: tokio_util::sync::CancellationToken::new(),
                tracker: Arc::new(Mutex::new(TurnDiffTracker::new())),
                call_id: "call-send-image".to_string(),
                tool_name: wai_tools::ToolName::plain(SEND_IMAGE_TOOL_NAME),
                source: ToolCallSource::Direct,
                payload: ToolPayload::Function {
                    arguments: json!({ "path": "missing.png" }).to_string(),
                },
            })
            .await;

        let Err(FunctionCallError::RespondToModel(message)) = result else {
            panic!("expected missing file error");
        };
        assert!(message.contains("unable to locate image"), "{message}");
    }
}
