use std::collections::BTreeMap;
use wai_code_mode::ToolDefinition as CodeModeToolDefinition;
use wai_tools::FreeformTool;
use wai_tools::FreeformToolFormat;
use wai_tools::ToolSpec;

/// Anthropic 系(经网关走 responses wire)拿不了 freeform 的 grammar 形态,降级成
/// 单字符串入参的函数工具。降级逻辑与 apply_patch 共用。
pub(crate) fn downgrade_exec_tool_to_function(spec: ToolSpec) -> ToolSpec {
    wai_tools::downgrade_freeform_to_function(
        spec,
        "Raw JavaScript source to execute, exactly as you would emit it inline.",
    )
}

pub(crate) fn create_code_mode_tool(
    enabled_tools: &[CodeModeToolDefinition],
    namespace_descriptions: &BTreeMap<String, wai_code_mode::ToolNamespaceDescription>,
    code_mode_only: bool,
    deferred_tools_available: bool,
) -> ToolSpec {
    const CODE_MODE_FREEFORM_GRAMMAR: &str = r#"
start: pragma_source | plain_source
pragma_source: PRAGMA_LINE NEWLINE SOURCE
plain_source: SOURCE

PRAGMA_LINE: /[ \t]*\/\/ @exec:[^\r\n]*/
NEWLINE: /\r?\n/
SOURCE: /[\s\S]+/
"#;

    ToolSpec::Freeform(FreeformTool {
        name: wai_code_mode::PUBLIC_TOOL_NAME.to_string(),
        description: wai_code_mode::build_exec_tool_description(
            enabled_tools,
            namespace_descriptions,
            code_mode_only,
            deferred_tools_available,
        ),
        format: FreeformToolFormat {
            r#type: "grammar".to_string(),
            syntax: "lark".to_string(),
            definition: CODE_MODE_FREEFORM_GRAMMAR.to_string(),
        },
    })
}
