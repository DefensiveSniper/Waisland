use std::collections::BTreeMap;
use wai_tools::JsonSchema;
use wai_tools::ResponsesApiTool;
use wai_tools::ToolSpec;

/// send_image 工具名:wai 主动把本地图片"发送给用户查看"。
/// 与 view_image(模型自己看图、消耗上下文)相对应,本工具只负责展示,
/// 处理方式与用户消息中发送图片一致 —— 传本地路径,由 waisland UI 直接渲染。
pub const SEND_IMAGE_TOOL_NAME: &str = "send_image";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SendImageToolOptions {
    /// 多环境会话时让模型指定 environment_id(对齐 view_image 的行为)。
    pub include_environment_id: bool,
}

/// 构建 send_image 的工具描述(进入模型 prompt)。
/// 关键点:向模型说明图片只渲染给用户、不会进入模型自己的上下文,
/// 引导模型在"想让用户看到一张图"时使用本工具而不是 view_image。
pub fn create_send_image_tool(options: SendImageToolOptions) -> ToolSpec {
    let mut properties = BTreeMap::from([(
        "path".to_string(),
        JsonSchema::string(Some(
            "Local filesystem path to the image file to show the user.".to_string(),
        )),
    )]);
    if options.include_environment_id {
        properties.insert(
            "environment_id".to_string(),
            JsonSchema::string(Some(
                "Environment id from <environment_context>. Omit to use the primary environment."
                    .to_string(),
            )),
        );
    }

    ToolSpec::Function(ResponsesApiTool {
        name: SEND_IMAGE_TOOL_NAME.to_string(),
        description: "Send a local image file to the user so it renders inline in the chat UI. \
Use this whenever you want the user to SEE an image — a screenshot you captured, a picture you \
downloaded or generated, a chart you produced, etc. The image is displayed to the user only; it \
is NOT added to your own context (use view_image if you need to inspect the image yourself)."
            .to_string(),
        strict: false,
        defer_loading: None,
        parameters: JsonSchema::object(
            properties,
            Some(vec!["path".to_string()]),
            Some(false.into()),
        ),
        output_schema: None,
    })
}
