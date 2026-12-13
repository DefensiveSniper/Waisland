use crate::function_tool::FunctionCallError;
use crate::tools::context::FunctionToolOutput;
use crate::tools::context::ToolInvocation;
use crate::tools::context::ToolPayload;
use crate::tools::context::ToolSearchOutput;
use crate::tools::context::boxed_tool_output;
use crate::tools::handlers::parse_arguments;
use crate::tools::handlers::tool_search_spec::create_tool_search_tool;
use crate::tools::handlers::tool_search_spec::create_universal_tool_search_tool;
use crate::tools::registry::CoreToolRuntime;
use crate::tools::registry::ToolExecutor;
use bm25::Document;
use bm25::Language;
use bm25::SearchEngine;
use bm25::SearchEngineBuilder;
use serde::Deserialize;
use std::collections::HashMap;
use wai_tools::LoadableToolSpec;
use wai_tools::TOOL_SEARCH_DEFAULT_LIMIT;
use wai_tools::TOOL_SEARCH_TOOL_NAME;
use wai_tools::ToolName;
use wai_tools::ToolSearchEntry;
use wai_tools::ToolSearchInfo;
use wai_tools::ToolSearchSourceInfo;
use wai_tools::ToolSpec;
use wai_tools::coalesce_loadable_tool_specs;

const UNIVERSAL_TOOL_SEARCH_DEFAULT_LIMIT: usize = 12;
const UNIVERSAL_TOOL_SEARCH_MAX_LIMIT: usize = 25;

#[derive(Clone, Copy, PartialEq, Eq)]
enum ToolSearchMode {
    NativeResponses,
    UniversalFunction,
}

#[derive(Clone)]
pub(crate) struct UniversalSearchEntry {
    pub(crate) tool_name: ToolName,
    pub(crate) display_name: String,
    pub(crate) summary: String,
    pub(crate) search_text: String,
}

#[derive(Deserialize)]
struct UniversalSearchArgs {
    query: String,
    #[serde(default)]
    limit: Option<usize>,
}

pub struct ToolSearchHandler {
    mode: ToolSearchMode,
    entries: Vec<ToolSearchEntry>,
    universal_entries: Vec<UniversalSearchEntry>,
    universal_search_lower: Vec<String>,
    search_source_infos: Vec<ToolSearchSourceInfo>,
    search_engine: SearchEngine<usize>,
}

impl ToolSearchHandler {
    pub(crate) fn new(search_infos: Vec<ToolSearchInfo>) -> Self {
        let mut entries = Vec::with_capacity(search_infos.len());
        let mut search_source_infos = Vec::new();
        for search_info in search_infos {
            entries.push(search_info.entry);
            if let Some(source_info) = search_info.source_info {
                search_source_infos.push(source_info);
            }
        }
        let documents: Vec<Document<usize>> = entries
            .iter()
            .map(|entry| entry.search_text.clone())
            .enumerate()
            .map(|(idx, search_text)| Document::new(idx, search_text))
            .collect();
        let search_engine =
            SearchEngineBuilder::<usize>::with_documents(Language::English, documents).build();

        Self {
            mode: ToolSearchMode::NativeResponses,
            entries,
            universal_entries: Vec::new(),
            universal_search_lower: Vec::new(),
            search_source_infos,
            search_engine,
        }
    }

    pub(crate) fn new_universal(
        universal_entries: Vec<UniversalSearchEntry>,
        search_source_infos: Vec<ToolSearchSourceInfo>,
    ) -> Self {
        let universal_search_lower = universal_entries
            .iter()
            .map(|entry| entry.search_text.to_lowercase())
            .collect::<Vec<_>>();
        let documents: Vec<Document<usize>> = universal_entries
            .iter()
            .map(|entry| entry.search_text.clone())
            .enumerate()
            .map(|(idx, search_text)| Document::new(idx, search_text))
            .collect();
        let search_engine =
            SearchEngineBuilder::<usize>::with_documents(Language::English, documents).build();

        Self {
            mode: ToolSearchMode::UniversalFunction,
            entries: Vec::new(),
            universal_entries,
            universal_search_lower,
            search_source_infos,
            search_engine,
        }
    }
}

#[async_trait::async_trait]
impl ToolExecutor<ToolInvocation> for ToolSearchHandler {
    fn tool_name(&self) -> ToolName {
        ToolName::plain(TOOL_SEARCH_TOOL_NAME)
    }

    fn spec(&self) -> ToolSpec {
        match self.mode {
            ToolSearchMode::NativeResponses => {
                create_tool_search_tool(&self.search_source_infos, TOOL_SEARCH_DEFAULT_LIMIT)
            }
            ToolSearchMode::UniversalFunction => create_universal_tool_search_tool(
                &self.search_source_infos,
                UNIVERSAL_TOOL_SEARCH_DEFAULT_LIMIT,
            ),
        }
    }

    fn supports_parallel_tool_calls(&self) -> bool {
        true
    }

    async fn handle(
        &self,
        invocation: ToolInvocation,
    ) -> Result<Box<dyn crate::tools::context::ToolOutput>, FunctionCallError> {
        let ToolInvocation {
            session, payload, ..
        } = invocation;

        match self.mode {
            ToolSearchMode::NativeResponses => {
                let args = match payload {
                    ToolPayload::ToolSearch { arguments } => arguments,
                    _ => {
                        return Err(FunctionCallError::Fatal(format!(
                            "{TOOL_SEARCH_TOOL_NAME} handler received unsupported payload"
                        )));
                    }
                };

                let query = args.query.trim();
                if query.is_empty() {
                    return Err(FunctionCallError::RespondToModel(
                        "query must not be empty".to_string(),
                    ));
                }
                let limit = args.limit.unwrap_or(TOOL_SEARCH_DEFAULT_LIMIT);

                if limit == 0 {
                    return Err(FunctionCallError::RespondToModel(
                        "limit must be greater than zero".to_string(),
                    ));
                }

                if self.entries.is_empty() {
                    return Ok(boxed_tool_output(ToolSearchOutput { tools: Vec::new() }));
                }

                let tools = self.search(query, limit)?;
                Ok(boxed_tool_output(ToolSearchOutput { tools }))
            }
            ToolSearchMode::UniversalFunction => {
                let arguments = match payload {
                    ToolPayload::Function { arguments } => arguments,
                    _ => {
                        return Err(FunctionCallError::Fatal(format!(
                            "{TOOL_SEARCH_TOOL_NAME} handler received unsupported payload"
                        )));
                    }
                };
                let args: UniversalSearchArgs = parse_arguments(&arguments)?;
                let query = args.query.trim();
                if query.is_empty() {
                    return Err(FunctionCallError::RespondToModel(
                        "query must not be empty".to_string(),
                    ));
                }
                let limit = args
                    .limit
                    .unwrap_or(UNIVERSAL_TOOL_SEARCH_DEFAULT_LIMIT)
                    .clamp(1, UNIVERSAL_TOOL_SEARCH_MAX_LIMIT);
                let matched = self.search_universal(query, limit);
                if matched.is_empty() {
                    return Ok(boxed_tool_output(FunctionToolOutput::from_text(
                        format!(
                            "No deferred tools matched \"{query}\". Try a broader keyword from the tool_search capability list."
                        ),
                        Some(true),
                    )));
                }
                let newly_added = session
                    .activate_deferred_tools(matched.iter().map(|entry| entry.tool_name.clone()))
                    .await;
                let lines = matched
                    .iter()
                    .map(|entry| format!("- {}: {}", entry.display_name, entry.summary))
                    .collect::<Vec<_>>()
                    .join("\n");
                let text = format!(
                    "Loaded {} tool(s) ({} newly activated) into this session:\n{}\nYou can call them directly in your next step.",
                    matched.len(),
                    newly_added.len(),
                    lines,
                );
                Ok(boxed_tool_output(FunctionToolOutput::from_text(
                    text,
                    Some(true),
                )))
            }
        }
    }
}

impl CoreToolRuntime for ToolSearchHandler {}

impl ToolSearchHandler {
    fn search(
        &self,
        query: &str,
        limit: usize,
    ) -> Result<Vec<LoadableToolSpec>, FunctionCallError> {
        let results = self
            .search_engine
            .search(query, limit)
            .into_iter()
            .map(|result| result.document.id)
            .filter_map(|id| self.entries.get(id));
        self.search_output_tools(results)
    }

    fn search_output_tools<'a>(
        &self,
        results: impl IntoIterator<Item = &'a ToolSearchEntry>,
    ) -> Result<Vec<LoadableToolSpec>, FunctionCallError> {
        Ok(coalesce_loadable_tool_specs(
            results.into_iter().map(|entry| entry.output.clone()),
        ))
    }

    fn search_universal(&self, query: &str, limit: usize) -> Vec<&UniversalSearchEntry> {
        if self.universal_entries.is_empty() {
            return Vec::new();
        }
        let query_lower = query.to_lowercase();
        let terms = query_lower
            .split(|ch: char| {
                ch.is_whitespace() || matches!(ch, ',' | ';' | '/' | '|' | '*' | '，' | '、')
            })
            .filter(|term| !term.is_empty())
            .collect::<Vec<_>>();

        let mut scores = HashMap::<usize, f32>::new();
        for (idx, entry) in self.universal_entries.iter().enumerate() {
            let name_lower = entry.tool_name.name.to_lowercase();
            let display_lower = entry.display_name.to_lowercase();
            let haystack = &self.universal_search_lower[idx];
            let mut score = 0.0_f32;
            for term in &terms {
                if name_lower == *term || display_lower == *term {
                    score += 1000.0;
                } else if name_lower.starts_with(term) || display_lower.starts_with(term) {
                    score += 400.0;
                } else if haystack.contains(term) {
                    score += 120.0;
                }
            }
            if score > 0.0 {
                scores.insert(idx, score);
            }
        }

        for result in self.search_engine.search(query, limit * 2) {
            if result.score > 0.0 {
                *scores.entry(result.document.id).or_insert(0.0) += result.score * 10.0;
            }
        }

        let mut ranked = scores.into_iter().collect::<Vec<_>>();
        ranked.sort_by(|(a_idx, a_score), (b_idx, b_score)| {
            b_score
                .total_cmp(a_score)
                .then_with(|| a_idx.cmp(b_idx))
        });
        ranked
            .into_iter()
            .take(limit)
            .filter_map(|(idx, _)| self.universal_entries.get(idx))
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tools::handlers::DynamicToolHandler;
    use crate::tools::handlers::McpHandler;
    use pretty_assertions::assert_eq;
    use rmcp::model::Tool;
    use std::sync::Arc;
    use wai_mcp::ToolInfo;
    use wai_protocol::dynamic_tools::DynamicToolSpec;
    use wai_tools::ResponsesApiNamespace;
    use wai_tools::ResponsesApiNamespaceTool;
    use wai_tools::ResponsesApiTool;

    #[test]
    fn mixed_search_results_coalesce_mcp_namespaces() {
        let dynamic_tools = [DynamicToolSpec {
            namespace: Some("codex_app".to_string()),
            name: "automation_update".to_string(),
            description: "Create, update, view, or delete recurring automations.".to_string(),
            input_schema: serde_json::json!({
                "type": "object",
                "properties": {
                    "mode": { "type": "string" },
                },
                "required": ["mode"],
                "additionalProperties": false,
            }),
            defer_loading: true,
        }];
        let mcp_tools = [
            tool_info("calendar", "create_event", "Create events"),
            tool_info("calendar", "list_events", "List events"),
        ];
        let mut search_infos = mcp_tools
            .iter()
            .map(|tool| {
                McpHandler::new(tool.clone())
                    .expect("MCP tool should convert")
                    .search_info()
                    .expect("MCP handler should return search info")
            })
            .collect::<Vec<_>>();
        search_infos.extend(dynamic_tools.iter().map(|tool| {
            DynamicToolHandler::new(tool)
                .expect("dynamic tool should convert")
                .search_info()
                .expect("dynamic handler should return search info")
        }));
        let handler = ToolSearchHandler::new(search_infos);
        let results = [
            &handler.entries[0],
            &handler.entries[2],
            &handler.entries[1],
        ];

        let tools = handler
            .search_output_tools(results)
            .expect("mixed search output should serialize");

        assert_eq!(
            tools,
            vec![
                LoadableToolSpec::Namespace(ResponsesApiNamespace {
                    name: "mcp__calendar".to_string(),
                    description: "Tools in the mcp__calendar namespace.".to_string(),
                    tools: vec![
                        ResponsesApiNamespaceTool::Function(ResponsesApiTool {
                            name: "create_event".to_string(),
                            description: "Create events desktop tool".to_string(),
                            strict: false,
                            defer_loading: Some(true),
                            parameters: wai_tools::JsonSchema::object(
                                Default::default(),
                                /*required*/ None,
                                Some(false.into()),
                            ),
                            output_schema: None,
                        }),
                        ResponsesApiNamespaceTool::Function(ResponsesApiTool {
                            name: "list_events".to_string(),
                            description: "List events desktop tool".to_string(),
                            strict: false,
                            defer_loading: Some(true),
                            parameters: wai_tools::JsonSchema::object(
                                Default::default(),
                                /*required*/ None,
                                Some(false.into()),
                            ),
                            output_schema: None,
                        }),
                    ],
                }),
                LoadableToolSpec::Namespace(ResponsesApiNamespace {
                    name: "codex_app".to_string(),
                    description: "Tools in the codex_app namespace.".to_string(),
                    tools: vec![ResponsesApiNamespaceTool::Function(ResponsesApiTool {
                        name: "automation_update".to_string(),
                        description: "Create, update, view, or delete recurring automations."
                            .to_string(),
                        strict: false,
                        defer_loading: Some(true),
                        parameters: wai_tools::JsonSchema::object(
                            std::collections::BTreeMap::from([(
                                "mode".to_string(),
                                wai_tools::JsonSchema::string(/*description*/ None),
                            )]),
                            Some(vec!["mode".to_string()]),
                            Some(false.into()),
                        ),
                        output_schema: None,
                    })],
                }),
            ],
        );
    }

    fn tool_info(server_name: &str, tool_name: &str, description_prefix: &str) -> ToolInfo {
        ToolInfo {
            server_name: server_name.to_string(),
            supports_parallel_tool_calls: false,
            server_origin: None,
            callable_name: tool_name.to_string(),
            callable_namespace: format!("mcp__{server_name}"),
            namespace_description: None,
            tool: Tool::new(
                tool_name.to_string(),
                format!("{description_prefix} desktop tool"),
                Arc::new(rmcp::model::object(serde_json::json!({
                    "type": "object",
                    "properties": {},
                    "additionalProperties": false,
                }))),
            ),
            connector_id: None,
            connector_name: None,
        }
    }
}
