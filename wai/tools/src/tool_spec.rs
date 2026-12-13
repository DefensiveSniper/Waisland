use crate::FreeformTool;
use crate::JsonSchema;
use crate::LoadableToolSpec;
use crate::ResponsesApiNamespace;
use crate::ResponsesApiNamespaceTool;
use crate::ResponsesApiTool;
use crate::ToolName;
use wai_protocol::config_types::WebSearchContextSize;
use wai_protocol::config_types::WebSearchFilters as ConfigWebSearchFilters;
use wai_protocol::config_types::WebSearchUserLocation as ConfigWebSearchUserLocation;
use wai_protocol::config_types::WebSearchUserLocationType;
use serde::Serialize;
use serde_json::Value;

/// When serialized as JSON, this produces a valid "Tool" in the OpenAI
/// Responses API.
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(tag = "type")]
pub enum ToolSpec {
    #[serde(rename = "function")]
    Function(ResponsesApiTool),
    #[serde(rename = "namespace")]
    Namespace(ResponsesApiNamespace),
    #[serde(rename = "tool_search")]
    ToolSearch {
        execution: String,
        description: String,
        parameters: JsonSchema,
    },
    #[serde(rename = "image_generation")]
    ImageGeneration { output_format: String },
    // TODO: Understand why we get an error on web_search although the API docs
    // say it's supported.
    // https://platform.openai.com/docs/guides/tools-web-search?api-mode=responses#:~:text=%7B%20type%3A%20%22web_search%22%20%7D%2C
    // The `external_web_access` field determines whether the web search is over
    // cached or live content.
    // https://platform.openai.com/docs/guides/tools-web-search#live-internet-access
    #[serde(rename = "web_search")]
    WebSearch {
        #[serde(skip_serializing_if = "Option::is_none")]
        external_web_access: Option<bool>,
        #[serde(skip_serializing_if = "Option::is_none")]
        filters: Option<ResponsesApiWebSearchFilters>,
        #[serde(skip_serializing_if = "Option::is_none")]
        user_location: Option<ResponsesApiWebSearchUserLocation>,
        #[serde(skip_serializing_if = "Option::is_none")]
        search_context_size: Option<WebSearchContextSize>,
        #[serde(skip_serializing_if = "Option::is_none")]
        search_content_types: Option<Vec<String>>,
    },
    #[serde(rename = "custom")]
    Freeform(FreeformTool),
}

/// hosted 与客户端两种联网搜索共用的工具名。二者互斥下发（见 core 的 spec_plan），
/// 故同名不会冲突；core 侧按此名探测客户端实现是否存在，据以抑制 hosted 工具。
pub const WEB_SEARCH_TOOL_NAME: &str = "web_search";

impl ToolSpec {
    pub fn name(&self) -> &str {
        match self {
            ToolSpec::Function(tool) => tool.name.as_str(),
            ToolSpec::Namespace(namespace) => namespace.name.as_str(),
            ToolSpec::ToolSearch { .. } => "tool_search",
            ToolSpec::ImageGeneration { .. } => "image_generation",
            ToolSpec::WebSearch { .. } => WEB_SEARCH_TOOL_NAME,
            ToolSpec::Freeform(tool) => tool.name.as_str(),
        }
    }
}

impl From<LoadableToolSpec> for ToolSpec {
    fn from(value: LoadableToolSpec) -> Self {
        match value {
            LoadableToolSpec::Function(tool) => ToolSpec::Function(tool),
            LoadableToolSpec::Namespace(namespace) => ToolSpec::Namespace(namespace),
        }
    }
}

/// Returns JSON values that are compatible with Function Calling in the
/// Responses API:
/// https://platform.openai.com/docs/guides/function-calling?api-mode=responses
pub fn create_tools_json_for_responses_api(
    tools: &[ToolSpec],
) -> Result<Vec<Value>, serde_json::Error> {
    let mut tools_json = Vec::new();

    for tool in tools {
        let json = serde_json::to_value(tool)?;
        tools_json.push(json);
    }

    Ok(tools_json)
}

/// freeform 工具降级为单字符串入参的函数工具。
///
/// 用在**走 responses wire 但上游是 Anthropic**（经网关转发）的场景：freeform 会被
/// 序列化成 `type:"custom"` + `format`，网关原样透传，而 Anthropic 的 `custom` 要求
/// `input_schema` → 上游 400。入参形状与 `create_tools_json_for_anthropic_api` 对齐。
pub fn downgrade_freeform_to_function(spec: ToolSpec, input_description: &str) -> ToolSpec {
    let ToolSpec::Freeform(tool) = spec else {
        return spec;
    };
    ToolSpec::Function(ResponsesApiTool {
        name: tool.name,
        description: tool.description,
        strict: false,
        defer_loading: None,
        parameters: JsonSchema::object(
            std::collections::BTreeMap::from([(
                "input".to_string(),
                JsonSchema::string(Some(input_description.to_string())),
            )]),
            Some(vec!["input".to_string()]),
            Some(false.into()),
        ),
        output_schema: None,
    })
}

/// 摊平后的一个函数工具（不支持 namespace / hosted 工具的协议共用）。
struct FlatFunctionTool {
    name: String,
    description: String,
    parameters: Value,
    strict: bool,
}

/// 把 wai 内部工具定义摊平成纯函数列表，供 Anthropic Messages 与 Chat Completions 共用：
/// - 函数型工具（`ToolSpec::Function`）参数 schema 原样传递；
/// - 自由格式工具（`ToolSpec::Freeform`）退化为单字符串入参 `{"input": string}`
///   （apply_patch / code mode 的 handler 均接受该形态）；
/// - namespace 工具（MCP、多代理等）摊平成普通函数，函数名取
///   [`ToolName::flattened_name`](crate::ToolName::flattened_name)；模型回调时只带摊平名，
///   由 core 的工具注册表按同一规则反查回原工具。摊平名撞上已有工具名时跳过，避免同名两份；
/// - 其余类型（web_search / tool_search / image_generation）是 Responses 协议的服务端能力，
///   这两个协议没有对应物，安全跳过。
fn flat_function_tools(tools: &[ToolSpec]) -> Result<Vec<FlatFunctionTool>, serde_json::Error> {
    let mut flat = Vec::new();
    let mut seen_names = std::collections::HashSet::new();
    let mut push = |tool: FlatFunctionTool| {
        if seen_names.insert(tool.name.clone()) {
            flat.push(tool);
        }
    };

    for tool in tools {
        match tool {
            ToolSpec::Function(tool) => push(FlatFunctionTool {
                name: tool.name.clone(),
                description: tool.description.clone(),
                parameters: serde_json::to_value(&tool.parameters)?,
                strict: tool.strict,
            }),
            ToolSpec::Freeform(tool) => push(FlatFunctionTool {
                name: tool.name.clone(),
                description: tool.description.clone(),
                parameters: serde_json::json!({
                    "type": "object",
                    "properties": {
                        "input": {
                            "type": "string",
                            "description": "Raw tool input payload"
                        }
                    },
                    "required": ["input"]
                }),
                strict: false,
            }),
            ToolSpec::Namespace(namespace) => {
                for ResponsesApiNamespaceTool::Function(tool) in &namespace.tools {
                    push(FlatFunctionTool {
                        name: ToolName::namespaced(namespace.name.clone(), tool.name.clone())
                            .flattened_name(),
                        description: tool.description.clone(),
                        parameters: serde_json::to_value(&tool.parameters)?,
                        strict: tool.strict,
                    });
                }
            }
            ToolSpec::ToolSearch { .. }
            | ToolSpec::ImageGeneration { .. }
            | ToolSpec::WebSearch { .. } => {}
        }
    }

    Ok(flat)
}

/// 将 wai 内部工具定义转换为 Anthropic Messages 协议的工具形状
/// `{name, description, input_schema}`；摊平规则见 [`flat_function_tools`]。
pub fn create_tools_json_for_anthropic_api(
    tools: &[ToolSpec],
) -> Result<Vec<Value>, serde_json::Error> {
    Ok(flat_function_tools(tools)?
        .into_iter()
        .map(|tool| {
            serde_json::json!({
                "name": tool.name,
                "description": tool.description,
                "input_schema": tool.parameters,
            })
        })
        .collect())
}

/// 将 wai 内部工具定义转换为 OpenAI Chat Completions 协议的 `tools` 数组，
/// 每个元素形如 `{"type":"function","function":{name, description, parameters}}`；
/// 摊平规则见 [`flat_function_tools`]。
///
/// - `strict` 只在为真时下发（不少兼容端点不认该字段）；
/// - 参数 schema 经 [`prune_dangling_required`] 收敛：Gemini（含经 OpenAI 兼容层）严格校验
///   `required` 只能引用 `properties` 里的字段，wai 个别工具用 `additionalProperties` 表达自由
///   对象、`required` 却指向未列出的键，Gemini 3 会直接 400。
pub fn create_tools_json_for_chat_completions_api(
    tools: &[ToolSpec],
) -> Result<Vec<Value>, serde_json::Error> {
    Ok(flat_function_tools(tools)?
        .into_iter()
        .map(|tool| {
            let mut function = serde_json::json!({
                "name": tool.name,
                "description": tool.description,
                "parameters": prune_dangling_required(tool.parameters),
            });
            if tool.strict {
                function["strict"] = Value::Bool(true);
            }
            serde_json::json!({ "type": "function", "function": function })
        })
        .collect())
}

/// 递归把 `required` 收敛为同层 `properties` 的子集，过滤后为空则删掉；只沿承载子 schema
/// 的 `properties` / `items` / `anyOf` / `oneOf` / `allOf` 下钻，字面量（`enum` / `default` 等）原样保留。
fn prune_dangling_required(value: Value) -> Value {
    let Value::Object(mut map) = value else {
        return value;
    };
    if let Some(Value::Object(props)) = map.get_mut("properties") {
        let pruned = std::mem::take(props)
            .into_iter()
            .map(|(key, schema)| (key, prune_dangling_required(schema)))
            .collect();
        *props = pruned;
    }
    if let Some(items) = map.remove("items") {
        map.insert("items".to_string(), prune_dangling_required(items));
    }
    for key in ["anyOf", "oneOf", "allOf"] {
        if let Some(Value::Array(variants)) = map.remove(key) {
            map.insert(
                key.to_string(),
                Value::Array(variants.into_iter().map(prune_dangling_required).collect()),
            );
        }
    }
    let defined: Vec<String> = map
        .get("properties")
        .and_then(Value::as_object)
        .map(|props| props.keys().cloned().collect())
        .unwrap_or_default();
    if let Some(Value::Array(required)) = map.get_mut("required") {
        required.retain(|v| {
            v.as_str()
                .is_some_and(|name| defined.iter().any(|d| d == name))
        });
        if required.is_empty() {
            map.remove("required");
        }
    }
    Value::Object(map)
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct ResponsesApiWebSearchFilters {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub allowed_domains: Option<Vec<String>>,
}

impl From<ConfigWebSearchFilters> for ResponsesApiWebSearchFilters {
    fn from(filters: ConfigWebSearchFilters) -> Self {
        Self {
            allowed_domains: filters.allowed_domains,
        }
    }
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct ResponsesApiWebSearchUserLocation {
    #[serde(rename = "type")]
    pub r#type: WebSearchUserLocationType,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub country: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub region: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub city: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub timezone: Option<String>,
}

impl From<ConfigWebSearchUserLocation> for ResponsesApiWebSearchUserLocation {
    fn from(user_location: ConfigWebSearchUserLocation) -> Self {
        Self {
            r#type: user_location.r#type,
            country: user_location.country,
            region: user_location.region,
            city: user_location.city,
            timezone: user_location.timezone,
        }
    }
}

#[cfg(test)]
#[path = "tool_spec_tests.rs"]
mod tests;
