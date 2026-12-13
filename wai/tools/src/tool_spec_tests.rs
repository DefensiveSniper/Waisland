use super::ResponsesApiNamespace;
use super::ResponsesApiWebSearchFilters;
use super::ResponsesApiWebSearchUserLocation;
use super::ToolSpec;
use crate::AdditionalProperties;
use crate::FreeformTool;
use crate::FreeformToolFormat;
use crate::JsonSchema;
use crate::ResponsesApiNamespaceTool;
use crate::ResponsesApiTool;
use crate::create_tools_json_for_responses_api;
use wai_protocol::config_types::WebSearchContextSize;
use wai_protocol::config_types::WebSearchFilters as ConfigWebSearchFilters;
use wai_protocol::config_types::WebSearchUserLocation as ConfigWebSearchUserLocation;
use wai_protocol::config_types::WebSearchUserLocationType;
use pretty_assertions::assert_eq;
use serde_json::json;
use std::collections::BTreeMap;

#[test]
fn web_search_config_converts_to_responses_api_types() {
    assert_eq!(
        ResponsesApiWebSearchFilters::from(ConfigWebSearchFilters {
            allowed_domains: Some(vec!["example.com".to_string()]),
        }),
        ResponsesApiWebSearchFilters {
            allowed_domains: Some(vec!["example.com".to_string()]),
        }
    );
    assert_eq!(
        ResponsesApiWebSearchUserLocation::from(ConfigWebSearchUserLocation {
            r#type: WebSearchUserLocationType::Approximate,
            country: Some("US".to_string()),
            region: Some("California".to_string()),
            city: Some("San Francisco".to_string()),
            timezone: Some("America/Los_Angeles".to_string()),
        }),
        ResponsesApiWebSearchUserLocation {
            r#type: WebSearchUserLocationType::Approximate,
            country: Some("US".to_string()),
            region: Some("California".to_string()),
            city: Some("San Francisco".to_string()),
            timezone: Some("America/Los_Angeles".to_string()),
        }
    );
}

#[test]
fn create_tools_json_for_responses_api_includes_top_level_name() {
    assert_eq!(
        create_tools_json_for_responses_api(&[ToolSpec::Function(ResponsesApiTool {
            name: "demo".to_string(),
            description: "A demo tool".to_string(),
            strict: false,
            defer_loading: None,
            parameters: JsonSchema::object(
                BTreeMap::from([("foo".to_string(), JsonSchema::string(/*description*/ None),)]),
                /*required*/ None,
                /*additional_properties*/ None
            ),
            output_schema: None,
        })])
        .expect("serialize tools"),
        vec![json!({
            "type": "function",
            "name": "demo",
            "description": "A demo tool",
            "strict": false,
            "parameters": {
                "type": "object",
                "properties": {
                    "foo": { "type": "string" }
                },
            },
        })]
    );
}

#[test]
fn namespace_tool_spec_serializes_expected_wire_shape() {
    assert_eq!(
        serde_json::to_value(ToolSpec::Namespace(ResponsesApiNamespace {
            name: "mcp__demo__".to_string(),
            description: "Demo tools".to_string(),
            tools: vec![ResponsesApiNamespaceTool::Function(ResponsesApiTool {
                name: "lookup_order".to_string(),
                description: "Look up an order".to_string(),
                strict: false,
                defer_loading: None,
                parameters: JsonSchema::object(
                    BTreeMap::from([(
                        "order_id".to_string(),
                        JsonSchema::string(/*description*/ None),
                    )]),
                    /*required*/ None,
                    /*additional_properties*/ None,
                ),
                output_schema: None,
            })],
        }))
        .expect("serialize namespace tool"),
        json!({
            "type": "namespace",
            "name": "mcp__demo__",
            "description": "Demo tools",
            "tools": [
                {
                    "type": "function",
                    "name": "lookup_order",
                    "description": "Look up an order",
                    "strict": false,
                    "parameters": {
                        "type": "object",
                        "properties": {
                            "order_id": { "type": "string" },
                        },
                    },
                },
            ],
        })
    );
}

#[test]
fn web_search_tool_spec_serializes_expected_wire_shape() {
    assert_eq!(
        serde_json::to_value(ToolSpec::WebSearch {
            external_web_access: Some(true),
            filters: Some(ResponsesApiWebSearchFilters {
                allowed_domains: Some(vec!["example.com".to_string()]),
            }),
            user_location: Some(ResponsesApiWebSearchUserLocation {
                r#type: WebSearchUserLocationType::Approximate,
                country: Some("US".to_string()),
                region: Some("California".to_string()),
                city: Some("San Francisco".to_string()),
                timezone: Some("America/Los_Angeles".to_string()),
            }),
            search_context_size: Some(WebSearchContextSize::High),
            search_content_types: Some(vec!["text".to_string(), "image".to_string()]),
        })
        .expect("serialize web_search"),
        json!({
            "type": "web_search",
            "external_web_access": true,
            "filters": {
                "allowed_domains": ["example.com"],
            },
            "user_location": {
                "type": "approximate",
                "country": "US",
                "region": "California",
                "city": "San Francisco",
                "timezone": "America/Los_Angeles",
            },
            "search_context_size": "high",
            "search_content_types": ["text", "image"],
        })
    );
}

#[test]
fn tool_search_tool_spec_serializes_expected_wire_shape() {
    assert_eq!(
        serde_json::to_value(ToolSpec::ToolSearch {
            execution: "sync".to_string(),
            description: "Search app tools".to_string(),
            parameters: JsonSchema::object(
                BTreeMap::from([(
                    "query".to_string(),
                    JsonSchema::string(Some("Tool search query".to_string()),),
                )]),
                Some(vec!["query".to_string()]),
                Some(AdditionalProperties::Boolean(false))
            ),
        })
        .expect("serialize tool_search"),
        json!({
            "type": "tool_search",
            "execution": "sync",
            "description": "Search app tools",
            "parameters": {
                "type": "object",
                "properties": {
                    "query": {
                        "type": "string",
                        "description": "Tool search query",
                    }
                },
                "required": ["query"],
                "additionalProperties": false,
            },
        })
    );
}

// —— chat 参数 schema 收敛（Gemini 3 经 OpenAI 兼容层同样严格，回归护栏）——

#[test]
fn chat_schema_prunes_required_to_defined_properties() {
    // computer.batch 的 items 形态：additionalProperties 自由对象 + 悬空 required。
    // required 必须被整体删除，否则 gemini-3 报 "required[0]: property is not defined" 而 400。
    let out = super::prune_dangling_required(json!({
        "type": "object",
        "additionalProperties": true,
        "properties": {},
        "required": ["action"],
    }));
    assert!(out.get("required").is_none());
    assert_eq!(
        out["additionalProperties"],
        json!(true),
        "其余关键字原样保留"
    );

    // 嵌套在 items 里的同样收敛；properties 非空时只丢悬空项
    let out = super::prune_dangling_required(json!({
        "type": "array",
        "items": {
            "type": "object",
            "properties": { "action": { "type": "string" } },
            "required": ["action", "ghost"],
        },
    }));
    assert_eq!(out["items"]["required"], json!(["action"]));
}

/// chat/completions：函数原样下发、freeform 降级为 `{input}`、namespace 摊平为
/// `ToolName::flattened_name`，hosted 工具（web_search 等）跳过。
#[test]
fn chat_completions_tools_flatten_namespaces_and_skip_hosted() {
    let function = ResponsesApiTool {
        name: "shell".to_string(),
        description: "Run a command".to_string(),
        strict: false,
        defer_loading: None,
        parameters: JsonSchema::object(
            BTreeMap::new(),
            /*required*/ None,
            /*additional_properties*/ None,
        ),
        output_schema: None,
    };
    let namespaced = ResponsesApiTool {
        name: "create_reminder".to_string(),
        description: "Create a reminder".to_string(),
        ..function.clone()
    };
    let tools = vec![
        ToolSpec::Function(function),
        ToolSpec::Freeform(FreeformTool {
            name: "apply_patch".to_string(),
            description: "Apply a patch".to_string(),
            format: FreeformToolFormat {
                r#type: "grammar".to_string(),
                syntax: "lark".to_string(),
                definition: "start: /.+/".to_string(),
            },
        }),
        ToolSpec::Namespace(ResponsesApiNamespace {
            name: "mcp__waisland__".to_string(),
            description: "Island tools".to_string(),
            tools: vec![ResponsesApiNamespaceTool::Function(namespaced)],
        }),
        ToolSpec::WebSearch {
            external_web_access: None,
            filters: None,
            user_location: None,
            search_context_size: None,
            search_content_types: None,
        },
    ];

    let json = crate::create_tools_json_for_chat_completions_api(&tools).unwrap();
    let names: Vec<&str> = json
        .iter()
        .map(|tool| tool["function"]["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        names,
        vec!["shell", "apply_patch", "mcp__waisland__create_reminder"]
    );
    assert!(json.iter().all(|tool| tool["type"] == json!("function")));
    assert_eq!(
        json[1]["function"]["parameters"]["required"],
        json!(["input"])
    );
    // strict=false 不下发该字段（不少兼容端点不认）
    assert!(json[0]["function"].get("strict").is_none());
}

/// Anthropic：MCP 等 namespace 工具同样摊平成普通函数下发（此前整组丢弃，模型看不到）。
#[test]
fn anthropic_tools_flatten_namespaces() {
    let namespaced = ResponsesApiTool {
        name: "create_reminder".to_string(),
        description: "Create a reminder".to_string(),
        strict: false,
        defer_loading: None,
        parameters: JsonSchema::object(
            BTreeMap::new(),
            /*required*/ None,
            /*additional_properties*/ None,
        ),
        output_schema: None,
    };
    let tools = vec![ToolSpec::Namespace(ResponsesApiNamespace {
        name: "mcp__waisland__".to_string(),
        description: "Island tools".to_string(),
        tools: vec![ResponsesApiNamespaceTool::Function(namespaced)],
    })];

    let json = crate::create_tools_json_for_anthropic_api(&tools).unwrap();
    assert_eq!(json.len(), 1);
    assert_eq!(json[0]["name"], json!("mcp__waisland__create_reminder"));
    assert_eq!(json[0]["description"], json!("Create a reminder"));
    assert!(json[0]["input_schema"].is_object());
}
