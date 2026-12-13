use std::sync::Arc;

use http::HeaderMap;
use serde::Deserialize;
use url::Url;
use wai_api::ReqwestTransport;
use wai_api::SearchClient;
use wai_api::SearchCommands;
use wai_api::SearchQuery;
use wai_api::SearchRequest;
use wai_api::SearchSettings;
use wai_core::web_search_action_detail;
use wai_extension_api::ExtensionTurnItem;
use wai_extension_api::FunctionCallError;
use wai_extension_api::ResponsesApiTool;
use wai_extension_api::ToolCall;
use wai_extension_api::ToolExecutor;
use wai_extension_api::ToolName;
use wai_extension_api::ToolOutput;
use wai_extension_api::ToolSpec;
use wai_extension_api::parse_tool_input_schema_without_compaction;
use wai_login::default_client::build_reqwest_client;
use wai_model_provider::SharedModelProvider;
use wai_protocol::items::McpToolCallStatus;
use wai_protocol::items::WebSearchItem;
use wai_protocol::items::WebSearchSource;
use wai_protocol::models::WebSearchAction;
use wai_tools::JsonToolOutput;
use wai_tools::ToolExposure;
use wai_tools::WEB_SEARCH_TOOL_NAME;

use crate::backend::GeminiBackend;
use crate::backend::SearchBackend;
use crate::backend::SearchHit;
use crate::backend::SearchResponse;
use crate::backend::run_search;
use crate::cache::SearchCache;
use crate::gemini::is_gemini_model;
use crate::gemini::search_with_gemini;
use crate::history::recent_input;
use crate::output::EncryptedSearchOutput;
use crate::schema::commands_schema;

const WEB_RUN_DESCRIPTION: &str = include_str!("../web_run_description.md");
const LOCAL_DESCRIPTION: &str = "\
Search the public web and return ranked results with titles, URLs and snippets. \
Use it whenever the answer depends on current events, prices, releases, or anything \
that may have changed after training. Every claim taken from a result must carry an \
inline citation — see `citation_format` in the tool output for the exact form.";
const DEFAULT_RESULT_COUNT: usize = 8;

/// 正文引用格式。刻意与内核 hosted 路径的产出对齐（`render_web_citation_markers` 产出
/// `[[N]](<url>)`），使两条检索链路在岛内渲染成同一种 `[1][2]` 角标，前端无需分别适配。
const CITATION_INSTRUCTION: &str = "\
Cite every fact you take from these results inline, immediately after the sentence \
that uses it, in exactly this Markdown form: [[N]](<URL>) — where N is the result's \
`ref` number and URL is its `url`. Example: 决赛在 8 月 2 日举行。[[1]](<https://example.com/a>) \
Reuse the same N for repeated references to the same source, and never invent a \
citation for a claim that is not in the results.";

/// 检索后端形态：官方 OpenAI 走上游加密检索；其余 provider 走本地后端链（Google / Brave / 豆包），
/// 未配置 Google Key 且主模型为 Gemini 时回退走 Gemini 对话端点的自有 Google Search。
pub(crate) enum SearchMode {
    Upstream {
        provider: SharedModelProvider,
        settings: SearchSettings,
    },
    Local {
        provider: SharedModelProvider,
        backends: Vec<Arc<dyn SearchBackend>>,
        cache: Arc<SearchCache>,
    },
}

pub(crate) struct WebSearchTool {
    pub(crate) session_id: String,
    pub(crate) mode: SearchMode,
}

#[derive(Deserialize, Default)]
struct LocalSearchArgs {
    #[serde(default)]
    query: String,
    #[serde(default)]
    count: Option<usize>,
}

#[async_trait::async_trait]
impl ToolExecutor<ToolCall> for WebSearchTool {
    fn tool_name(&self) -> ToolName {
        ToolName::plain(WEB_SEARCH_TOOL_NAME)
    }

    fn spec(&self) -> ToolSpec {
        match &self.mode {
            SearchMode::Upstream { .. } => {
                // 不做 schema 压缩：保留字段描述，与 hosted 工具定义对齐。
                let parameters = match parse_tool_input_schema_without_compaction(&commands_schema())
                {
                    Ok(parameters) => parameters,
                    Err(err) => panic!("search command schema should parse: {err}"),
                };
                ToolSpec::Function(ResponsesApiTool {
                    name: WEB_SEARCH_TOOL_NAME.to_string(),
                    description: WEB_RUN_DESCRIPTION.to_string(),
                    strict: false,
                    parameters,
                    output_schema: None,
                    defer_loading: None,
                })
            }
            // 本地后端只会检索，故 schema 刻意只留 query/count：暴露 open/click/find
            // 这类做不到的能力会诱导模型走空。
            SearchMode::Local { .. } => ToolSpec::Function(ResponsesApiTool {
                name: WEB_SEARCH_TOOL_NAME.to_string(),
                description: LOCAL_DESCRIPTION.to_string(),
                strict: false,
                parameters: local_args_schema(),
                output_schema: None,
                defer_loading: None,
            }),
        }
    }

    /// 上游检索的结果是加密载荷,只能原样回给模型;本地后端出的是普通 JSON,code mode 的
    /// `exec` 里也能调(`tools.web_search`),否则模型在脚本里撞上 not a function 会以为没有联网搜索。
    fn exposure(&self) -> ToolExposure {
        match self.mode {
            SearchMode::Upstream { .. } => ToolExposure::DirectModelOnly,
            SearchMode::Local { .. } => ToolExposure::Direct,
        }
    }

    fn supports_parallel_tool_calls(&self) -> bool {
        true
    }

    async fn handle(&self, call: ToolCall) -> Result<Box<dyn ToolOutput>, FunctionCallError> {
        match &self.mode {
            SearchMode::Upstream { provider, settings } => {
                self.handle_upstream(call, provider, settings).await
            }
            SearchMode::Local {
                provider,
                backends,
                cache,
            } => self.handle_local(call, provider, backends, cache).await,
        }
    }
}

impl WebSearchTool {
    async fn handle_upstream(
        &self,
        call: ToolCall,
        provider: &SharedModelProvider,
        settings: &SearchSettings,
    ) -> Result<Box<dyn ToolOutput>, FunctionCallError> {
        let commands = parse_commands(&call)?;
        let command_action = command_action(&commands);
        let api_provider = provider
            .api_provider()
            .await
            .map_err(|err| FunctionCallError::Fatal(err.to_string()))?;
        let auth = provider
            .api_auth()
            .await
            .map_err(|err| FunctionCallError::Fatal(err.to_string()))?;
        let client = SearchClient::new(
            ReqwestTransport::new(build_reqwest_client()),
            api_provider,
            auth,
        );
        let request = SearchRequest {
            id: self.session_id.clone(),
            model: call.model.clone(),
            reasoning: None,
            input: recent_input(call.conversation_history.items()),
            commands: Some(commands),
            settings: Some(settings.clone()),
            max_output_tokens: Some(
                u64::try_from(call.truncation_policy.token_budget()).unwrap_or(u64::MAX),
            ),
        };
        call.turn_item_emitter
            .emit_started(web_search_item(
                &call.call_id,
                WebSearchAction::Other,
                None,
                Some(McpToolCallStatus::InProgress),
                Vec::new(),
            ))
            .await;
        let response = client
            .search(&request, HeaderMap::new())
            .await
            .map_err(|err| FunctionCallError::Fatal(err.to_string()))?;
        call.turn_item_emitter
            .emit_completed(web_search_item(
                &call.call_id,
                command_action,
                Some(WEB_SEARCH_TOOL_NAME.to_string()),
                Some(McpToolCallStatus::Completed),
                Vec::new(),
            ))
            .await;

        Ok(Box::new(EncryptedSearchOutput::new(
            response.encrypted_output,
        )))
    }

    async fn handle_local(
        &self,
        call: ToolCall,
        provider: &SharedModelProvider,
        backends: &[Arc<dyn SearchBackend>],
        cache: &SearchCache,
    ) -> Result<Box<dyn ToolOutput>, FunctionCallError> {
        let args: LocalSearchArgs = parse_local_args(&call)?;
        let query = args.query.trim();
        if query.is_empty() {
            return Err(FunctionCallError::RespondToModel(
                "web_search 需要非空的 query 参数。".to_string(),
            ));
        }
        let count = args.count.unwrap_or(DEFAULT_RESULT_COUNT).clamp(1, 20);

        let action = WebSearchAction::Search {
            query: Some(query.to_string()),
            queries: None,
        };
        // started 就带上真实 query，岛内状态可以立刻显示「联网搜索 "xxx"…」而非泛化文案。
        // 此刻还不知道会由哪个 provider 出结果，provider 留空，completed 时再补。
        call.turn_item_emitter
            .emit_started(web_search_item(
                &call.call_id,
                action.clone(),
                None,
                Some(McpToolCallStatus::InProgress),
                Vec::new(),
            ))
            .await;

        // 仅在未配置独立 google provider 时，才让 Gemini 聊天模型优先复用对话端点的自有搜索。
        let has_google_backend = backends.iter().any(|b| b.id() == GeminiBackend::ID);
        let gemini_failure = if is_gemini_model(&call.model) && !has_google_backend {
            let native_outcome = cache
                .get_or_execute(&call.turn_id, "gemini-native", query, count, || async {
                    let gemini = search_with_gemini(provider, &call.model, query, count).await?;
                    Ok(SearchResponse {
                        hits: gemini.hits,
                        summary: gemini.summary,
                        queries: gemini.queries,
                        provider: Some(WEB_SEARCH_TOOL_NAME),
                    })
                })
                .await;
            match native_outcome {
                Ok(resp) => {
                    tracing::debug!(
                        provider = WEB_SEARCH_TOOL_NAME,
                        queries = ?resp.queries,
                        hit_count = resp.hits.len(),
                        "web_search completed"
                    );
                    let completed_action = if resp.queries.len() > 1 {
                        WebSearchAction::Search {
                            query: Some(query.to_string()),
                            queries: Some(resp.queries.clone()),
                        }
                    } else {
                        action
                    };
                    let sources = hits_to_sources(&resp.hits);
                    call.turn_item_emitter
                        .emit_completed(web_search_item(
                            &call.call_id,
                            completed_action,
                            Some(WEB_SEARCH_TOOL_NAME.to_string()),
                            Some(McpToolCallStatus::Completed),
                            sources,
                        ))
                        .await;
                    return Ok(format_hits_output(
                        query,
                        &resp.hits,
                        resp.summary,
                        resp.queries,
                        Some(WEB_SEARCH_TOOL_NAME),
                    ));
                }
                Err(err) => Some(err),
            }
        } else {
            None
        };

        // 未配置任何 provider 时同样要给出**明确拒绝**，而不是让工具消失：工具缺席会
        // 逼模型即兴发挥（猜 shell 命令）并最终编造搜索结果。
        if backends.is_empty() {
            call.turn_item_emitter
                .emit_completed(web_search_item(
                    &call.call_id,
                    action,
                    None,
                    Some(McpToolCallStatus::Failed),
                    Vec::new(),
                ))
                .await;
            let reason = match gemini_failure {
                Some(err) => format!("Gemini 自有搜索失败：{err}"),
                None => "未配置任何搜索 provider（请在设置 ▸ 联网搜索中填写 API Key）".to_string(),
            };
            return Err(FunctionCallError::RespondToModel(unavailable_message(
                &reason,
            )));
        }

        let scope = backends
            .iter()
            .map(|backend| backend.id())
            .collect::<Vec<_>>()
            .join(",");
        let outcome = cache
            .get_or_execute(&call.turn_id, &scope, query, count, || {
                run_search(backends, query, count)
            })
            .await;

        if let Ok(resp) = &outcome {
            tracing::debug!(
                provider = resp.provider.unwrap_or("none"),
                queries = ?resp.queries,
                hit_count = resp.hits.len(),
                "web_search completed"
            );
        }

        // 回退链下首选可能已静默失效，故上报**实际出结果的** provider 而非配置里的首选。
        let actual_provider = outcome
            .as_ref()
            .ok()
            .and_then(|resp| {
                resp.provider
                    .or_else(|| resp.hits.first().map(|hit| hit.source))
            })
            .map(str::to_string);
        let completed_action = match &outcome {
            Ok(resp) if !resp.queries.is_empty() => WebSearchAction::Search {
                query: Some(query.to_string()),
                queries: Some(resp.queries.clone()),
            },
            _ => action,
        };
        // 检索失败必须让 UI 可见：否则模型声称搜过、界面也显示成功，用户无从核验。
        let status = if outcome.is_ok() {
            McpToolCallStatus::Completed
        } else {
            McpToolCallStatus::Failed
        };
        let sources = outcome
            .as_ref()
            .map(|resp| hits_to_sources(&resp.hits))
            .unwrap_or_default();
        call.turn_item_emitter
            .emit_completed(web_search_item(
                &call.call_id,
                completed_action,
                actual_provider,
                Some(status),
                sources,
            ))
            .await;

        match outcome {
            Ok(resp) => Ok(format_hits_output(
                query,
                &resp.hits,
                resp.summary,
                resp.queries,
                resp.provider,
            )),
            Err(detail) => {
                let reason = match gemini_failure {
                    Some(gemini_err) => format!("gemini: {gemini_err}；{detail}"),
                    None => detail,
                };
                Err(FunctionCallError::RespondToModel(unavailable_message(
                    &reason,
                )))
            }
        }
    }
}

fn hits_to_sources(hits: &[SearchHit]) -> Vec<WebSearchSource> {
    hits.iter()
        .map(|hit| WebSearchSource {
            url: hit.url.clone(),
            title: hit.title.clone(),
        })
        .collect()
}

fn format_hits_output(
    query: &str,
    hits: &[SearchHit],
    summary: Option<String>,
    queries: Vec<String>,
    provider: Option<&'static str>,
) -> Box<dyn ToolOutput> {
    if hits.is_empty() {
        let mut payload = serde_json::json!({
            "status": "SEARCH_EMPTY",
            "query": query,
            "results": [],
            "note": "检索成功但没有匹配结果。可以如实告知用户没找到，不要编造结果。",
        });
        if !queries.is_empty() {
            payload["web_search_queries"] = serde_json::json!(queries);
        }
        return Box::new(JsonToolOutput::new(payload));
    }
    let results: Vec<_> = hits
        .iter()
        .enumerate()
        .map(|(index, hit)| {
            serde_json::json!({
                // 供正文引用的编号，与 citation_format 配合。
                "ref": index + 1,
                "title": hit.title,
                "url": hit.url,
                "snippet": hit.snippet,
                "published_at": hit.published_at,
                "score": hit.score,
                "source": hit.source,
            })
        })
        .collect();
    let mut payload = serde_json::json!({
        "status": "SEARCH_OK",
        "query": query,
        "results": results,
        "citation_format": CITATION_INSTRUCTION,
    });
    if let Some(provider) = provider {
        payload["provider"] = serde_json::Value::String(provider.to_string());
    }
    if let Some(summary) = summary {
        payload["summary"] = serde_json::Value::String(summary);
    }
    if !queries.is_empty() {
        payload["web_search_queries"] = serde_json::json!(queries);
    }
    Box::new(JsonToolOutput::new(payload))
}

/// 搜索不可用时回给模型的文本。必须是**指令**而不只是描述——模型收到「参数错误」
/// 「命令不存在」这类技术性报错时会理解成"调用姿势不对"，重试无果后便编造搜索结果。
fn unavailable_message(reason: &str) -> String {
    format!(
        "SEARCH_UNAVAILABLE: 联网搜索不可用（原因：{reason}）。\n\
         你没有执行任何搜索，也没有获得任何搜索结果。\n\
         禁止声称你已搜索过，禁止编造来源、链接或引用。\n\
         请直接告知用户联网搜索当前不可用。"
    )
}

fn local_args_schema() -> wai_tools::JsonSchema {
    let schema = serde_json::json!({
        "type": "object",
        "properties": {
            "query": { "type": "string", "description": "Search query." },
            "count": {
                "type": "integer",
                "description": "Maximum number of results to return (1-20, default 8).",
            },
        },
        "required": ["query"],
        "additionalProperties": false,
    });
    match serde_json::from_value(schema) {
        Ok(parsed) => parsed,
        Err(err) => panic!("local web_search schema should parse: {err}"),
    }
}

fn parse_local_args(call: &ToolCall) -> Result<LocalSearchArgs, FunctionCallError> {
    let arguments = call.function_arguments()?;
    if arguments.trim().is_empty() {
        return Ok(LocalSearchArgs::default());
    }
    serde_json::from_str(arguments)
        .map_err(|err| FunctionCallError::RespondToModel(err.to_string()))
}

fn parse_commands(call: &ToolCall) -> Result<SearchCommands, FunctionCallError> {
    let arguments = call.function_arguments()?;
    if arguments.trim().is_empty() {
        return Ok(SearchCommands::default());
    }

    serde_json::from_str(arguments)
        .map_err(|err| FunctionCallError::RespondToModel(err.to_string()))
}

fn command_action(commands: &SearchCommands) -> WebSearchAction {
    commands
        .search_query
        .as_deref()
        .and_then(query_action)
        .or_else(|| commands.image_query.as_deref().and_then(query_action))
        .or_else(|| {
            commands
                .open
                .as_deref()
                .and_then(|operations| operations.first())
                .and_then(|operation| {
                    literal_url(&operation.ref_id)
                        .map(|url| WebSearchAction::OpenPage { url: Some(url) })
                })
        })
        .or_else(|| {
            commands
                .find
                .as_deref()
                .and_then(|operations| operations.first())
                .map(|operation| WebSearchAction::FindInPage {
                    url: literal_url(&operation.ref_id),
                    pattern: Some(operation.pattern.clone()),
                })
        })
        .unwrap_or(WebSearchAction::Other)
}

fn query_action(queries: &[SearchQuery]) -> Option<WebSearchAction> {
    match queries {
        [] => None,
        [query] => Some(WebSearchAction::Search {
            query: Some(query.q.clone()),
            queries: None,
        }),
        queries => Some(WebSearchAction::Search {
            query: None,
            queries: Some(queries.iter().map(|query| query.q.clone()).collect()),
        }),
    }
}

fn literal_url(ref_id: &str) -> Option<String> {
    Url::parse(ref_id).is_ok().then(|| ref_id.to_string())
}

/// `id` 必须始终用 call_id：岛侧按该 id 去重覆盖处理过程行，用空串会让多次搜索塌成一行。
fn web_search_item(
    call_id: &str,
    action: WebSearchAction,
    provider: Option<String>,
    status: Option<McpToolCallStatus>,
    sources: Vec<WebSearchSource>,
) -> ExtensionTurnItem {
    ExtensionTurnItem::WebSearch(WebSearchItem {
        id: call_id.to_string(),
        query: web_search_action_detail(&action),
        action,
        provider,
        status,
        sources,
    })
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;
    use std::sync::Mutex;
    use std::sync::atomic::AtomicUsize;
    use std::sync::atomic::Ordering;

    use pretty_assertions::assert_eq;
    use serde_json::json;
    use wai_api::SearchCommands;
    use wai_extension_api::ExtensionTurnItem;
    use wai_extension_api::FunctionCallError;
    use wai_extension_api::ToolCall;
    use wai_extension_api::ToolExecutor;
    use wai_extension_api::ToolName;
    use wai_login::AuthManager;
    use wai_login::CodexAuth;
    use wai_model_provider::create_model_provider;
    use wai_model_provider_info::ModelProviderInfo;
    use wai_model_provider_info::WireApi;
    use wai_protocol::items::McpToolCallStatus;
    use wai_protocol::models::WebSearchAction;
    use wai_tools::ConversationHistory;
    use wai_tools::ToolPayload;
    use wai_tools::TurnItemEmissionFuture;
    use wai_tools::TurnItemEmitter;
    use wai_tools::WEB_SEARCH_TOOL_NAME;
    use wai_utils_output_truncation::TruncationPolicy;
    use wiremock::Mock;
    use wiremock::MockServer;
    use wiremock::ResponseTemplate;
    use wiremock::matchers::method;
    use wiremock::matchers::path;

    use super::SearchMode;
    use super::WebSearchTool;
    use super::command_action;
    use crate::backend::GeminiBackend;
    use crate::backend::SearchBackend;
    use crate::backend::SearchHit;
    use crate::backend::SearchResponse;
    use crate::cache::SearchCache;

    #[derive(Default)]
    struct RecordingEmitter {
        completed: Mutex<Vec<ExtensionTurnItem>>,
    }

    impl TurnItemEmitter for RecordingEmitter {
        fn emit_started<'a>(&'a self, _item: ExtensionTurnItem) -> TurnItemEmissionFuture<'a> {
            Box::pin(std::future::ready(()))
        }

        fn emit_completed<'a>(&'a self, item: ExtensionTurnItem) -> TurnItemEmissionFuture<'a> {
            if let Ok(mut guard) = self.completed.lock() {
                guard.push(item);
            }
            Box::pin(std::future::ready(()))
        }
    }

    struct CountingLocalBackend {
        calls: Arc<AtomicUsize>,
    }

    #[async_trait::async_trait]
    impl SearchBackend for CountingLocalBackend {
        fn id(&self) -> &'static str {
            "brave"
        }

        async fn search(&self, _query: &str, _count: usize) -> Result<SearchResponse, String> {
            self.calls.fetch_add(1, Ordering::SeqCst);
            Ok(SearchResponse::from_hits(
                "brave",
                vec![SearchHit {
                    title: "Fallback Title".to_string(),
                    url: "https://brave.example.com/item".to_string(),
                    snippet: "fallback snippet".to_string(),
                    published_at: None,
                    score: None,
                    source: "brave",
                }],
            ))
        }
    }

    fn make_call(model: &str, emitter: Arc<RecordingEmitter>) -> ToolCall {
        ToolCall {
            turn_id: "turn-1".to_string(),
            call_id: "call-1".to_string(),
            tool_name: ToolName::plain(WEB_SEARCH_TOOL_NAME),
            model: model.to_string(),
            truncation_policy: TruncationPolicy::Tokens(10_000),
            conversation_history: ConversationHistory::default(),
            turn_item_emitter: emitter,
            payload: ToolPayload::Function {
                arguments: json!({ "query": "rust release" }).to_string(),
            },
        }
    }

    #[tokio::test]
    async fn gemini_model_prefers_native_google_search_over_local_backends() {
        let server = MockServer::start().await;
        let sse_chunk = json!({
            "candidates": [{
                "content": { "role": "model", "parts": [{ "text": "Rust 1.90 已发布。" }] },
                "groundingMetadata": {
                    "webSearchQueries": ["rust release", "rust blog latest"],
                    "groundingChunks": [
                        { "web": { "uri": "https://blog.rust-lang.org", "title": "Rust Blog" } }
                    ]
                }
            }]
        });
        Mock::given(method("POST"))
            .and(path(
                "/v1beta/models/gemini-3.1-pro-preview:streamGenerateContent",
            ))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_string(format!("data: {sse_chunk}\n\ndata: [DONE]\n")),
            )
            .expect(1)
            .mount(&server)
            .await;

        let local_calls = Arc::new(AtomicUsize::new(0));
        let provider = create_model_provider(
            ModelProviderInfo {
                name: "Local".to_string(),
                base_url: Some(format!("{}/v1", server.uri())),
                experimental_bearer_token: Some("key".to_string()),
                wire_api: WireApi::Chat,
                ..Default::default()
            },
            Some(AuthManager::from_auth_for_testing(CodexAuth::from_api_key(
                "unused",
            ))),
        );
        let tool = WebSearchTool {
            session_id: "sess".to_string(),
            mode: SearchMode::Local {
                provider,
                backends: vec![Arc::new(CountingLocalBackend {
                    calls: Arc::clone(&local_calls),
                })],
                cache: Arc::new(SearchCache::default()),
            },
        };

        let emitter = Arc::new(RecordingEmitter::default());
        let call = make_call("gemini-3.1-pro-preview", Arc::clone(&emitter));
        let req_payload = call.payload.clone();
        let output = tool
            .handle(call)
            .await
            .expect("Gemini 自有搜索应成功");

        assert_eq!(
            local_calls.load(Ordering::SeqCst),
            0,
            "Gemini 自有搜索成功时不应消耗自定义搜索引擎配额"
        );
        let payload = output
            .post_tool_use_response("call-1", &req_payload)
            .expect("json response");
        assert_eq!(payload["status"], "SEARCH_OK");
        assert_eq!(payload["results"][0]["source"], WEB_SEARCH_TOOL_NAME);

        let completed = emitter.completed.lock().expect("lock");
        assert_eq!(completed.len(), 1);
        let ExtensionTurnItem::WebSearch(item) = &completed[0] else {
            panic!("expected WebSearch item");
        };
        assert_eq!(item.provider.as_deref(), Some(WEB_SEARCH_TOOL_NAME));
        assert_eq!(item.status, Some(McpToolCallStatus::Completed));
        assert_eq!(item.sources.len(), 1);
    }

    #[tokio::test]
    async fn gemini_model_falls_back_to_local_backend_when_native_endpoint_unavailable() {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/v1beta/models/gemini-2.5-pro:streamGenerateContent"))
            .respond_with(ResponseTemplate::new(404).set_body_string("not found"))
            .expect(1)
            .mount(&server)
            .await;

        let local_calls = Arc::new(AtomicUsize::new(0));
        let provider = create_model_provider(
            ModelProviderInfo {
                name: "Local".to_string(),
                base_url: Some(format!("{}/v1", server.uri())),
                wire_api: WireApi::Chat,
                ..Default::default()
            },
            None,
        );
        let tool = WebSearchTool {
            session_id: "sess".to_string(),
            mode: SearchMode::Local {
                provider,
                backends: vec![Arc::new(CountingLocalBackend {
                    calls: Arc::clone(&local_calls),
                })],
                cache: Arc::new(SearchCache::default()),
            },
        };

        let emitter = Arc::new(RecordingEmitter::default());
        let call = make_call("google/gemini-2.5-pro", Arc::clone(&emitter));
        let req_payload = call.payload.clone();
        let output = tool
            .handle(call)
            .await
            .expect("Gemini 原生端点不可用时应回退自定义引擎");

        assert_eq!(local_calls.load(Ordering::SeqCst), 1);
        let payload = output
            .post_tool_use_response("call-1", &req_payload)
            .expect("json response");
        assert_eq!(payload["results"][0]["source"], "brave");

        let completed = emitter.completed.lock().expect("lock");
        let ExtensionTurnItem::WebSearch(item) = &completed[0] else {
            panic!("expected WebSearch item");
        };
        assert_eq!(item.provider.as_deref(), Some("brave"));
        assert_eq!(item.status, Some(McpToolCallStatus::Completed));
    }

    #[tokio::test]
    async fn gemini_failure_without_local_backend_reports_unavailable_directive() {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/v1beta/models/gemini-2.5-pro:streamGenerateContent"))
            .respond_with(ResponseTemplate::new(403).set_body_string("permission denied"))
            .expect(1)
            .mount(&server)
            .await;

        let provider = create_model_provider(
            ModelProviderInfo {
                name: "Local".to_string(),
                base_url: Some(format!("{}/v1", server.uri())),
                wire_api: WireApi::Chat,
                ..Default::default()
            },
            None,
        );
        let tool = WebSearchTool {
            session_id: "sess".to_string(),
            mode: SearchMode::Local {
                provider,
                backends: Vec::new(),
                cache: Arc::new(SearchCache::default()),
            },
        };

        let emitter = Arc::new(RecordingEmitter::default());
        let Err(err) = tool
            .handle(make_call("gemini-2.5-pro", Arc::clone(&emitter)))
            .await
        else {
            panic!("无回退时应返回明确拒绝");
        };
        match err {
            FunctionCallError::RespondToModel(msg) => {
                assert!(msg.contains("SEARCH_UNAVAILABLE"), "{msg}");
                assert!(msg.contains("Gemini 自有搜索失败"), "{msg}");
            }
            other => panic!("unexpected error variant: {other:?}"),
        }

        let completed = emitter.completed.lock().expect("lock");
        let ExtensionTurnItem::WebSearch(item) = &completed[0] else {
            panic!("expected WebSearch item");
        };
        assert_eq!(item.provider, None);
        assert_eq!(item.status, Some(McpToolCallStatus::Failed));
    }

    #[tokio::test]
    async fn gpt_model_with_google_backend_returns_google_sources_and_caches_repeat_query() {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/v1beta/models/gemini-3.5-flash-lite:generateContent"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({
                "candidates": [{
                    "content": { "role": "model", "parts": [{ "text": "Rust 1.90 已发布。" }] },
                    "groundingMetadata": {
                        "webSearchQueries": ["rust release", "rust 1.90"],
                        "groundingChunks": [
                            { "web": { "uri": "https://blog.rust-lang.org", "title": "Rust Blog" } }
                        ]
                    }
                }]
            })))
            .expect(1)
            .mount(&server)
            .await;

        let provider = create_model_provider(
            ModelProviderInfo {
                name: "Local".to_string(),
                base_url: Some("http://127.0.0.1:8317/v1".to_string()),
                wire_api: WireApi::Responses,
                ..Default::default()
            },
            None,
        );
        let tool = WebSearchTool {
            session_id: "sess".to_string(),
            mode: SearchMode::Local {
                provider,
                backends: vec![Arc::new(GeminiBackend {
                    api_key: "google-secret-key".to_string(),
                    endpoint: server.uri(),
                    model: GeminiBackend::DEFAULT_MODEL.to_string(),
                })],
                cache: Arc::new(SearchCache::default()),
            },
        };

        let emitter = Arc::new(RecordingEmitter::default());
        let call1 = make_call("gpt-6.2-sol", Arc::clone(&emitter));
        let payload1 = call1.payload.clone();
        let output1 = tool
            .handle(call1)
            .await
            .expect("gpt-6.2-sol 配置 Google key 后应返回 Google 来源");

        let json1 = output1
            .post_tool_use_response("call-1", &payload1)
            .expect("json response");
        assert_eq!(json1["status"], "SEARCH_OK");
        assert_eq!(json1["provider"], "google");
        assert_eq!(json1["results"][0]["source"], "google");
        assert_eq!(json1["results"][0]["ref"], 1);
        assert_eq!(json1["results"][0]["url"], "https://blog.rust-lang.org");
        assert_eq!(
            json1["web_search_queries"],
            json!(["rust release", "rust 1.90"])
        );
        assert!(json1["summary"].as_str().is_some());
        assert!(json1["citation_format"].as_str().is_some());

        // 同查询二次调用应命中 10 分钟缓存，不再请求上游（mock expect(1) 校验）。
        let mut call2 = make_call("gpt-6.2-sol", Arc::clone(&emitter));
        call2.call_id = "call-2".to_string();
        call2.payload = ToolPayload::Function {
            arguments: json!({ "query": "  Rust  Release " }).to_string(),
        };
        let output2 = tool.handle(call2).await.expect("缓存命中应成功");
        let json2 = output2
            .post_tool_use_response("call-2", &payload1)
            .expect("json response");
        assert_eq!(json2["results"][0]["source"], "google");

        let completed = emitter.completed.lock().expect("lock");
        assert_eq!(completed.len(), 2);
        let ExtensionTurnItem::WebSearch(item) = &completed[0] else {
            panic!("expected WebSearch item");
        };
        assert_eq!(item.provider.as_deref(), Some("google"));
        assert_eq!(item.sources.len(), 1);
        server.verify().await;
    }

    #[tokio::test]
    async fn google_429_falls_back_to_brave_for_gpt_model() {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/v1beta/models/gemini-3.5-flash-lite:generateContent"))
            .respond_with(ResponseTemplate::new(429).set_body_string("rate limited"))
            .expect(1)
            .mount(&server)
            .await;

        let local_calls = Arc::new(AtomicUsize::new(0));
        let provider = create_model_provider(
            ModelProviderInfo {
                name: "Local".to_string(),
                base_url: Some("http://127.0.0.1:8317/v1".to_string()),
                wire_api: WireApi::Responses,
                ..Default::default()
            },
            None,
        );
        let tool = WebSearchTool {
            session_id: "sess".to_string(),
            mode: SearchMode::Local {
                provider,
                backends: vec![
                    Arc::new(GeminiBackend {
                        api_key: "google-secret-key".to_string(),
                        endpoint: server.uri(),
                        model: GeminiBackend::DEFAULT_MODEL.to_string(),
                    }),
                    Arc::new(CountingLocalBackend {
                        calls: Arc::clone(&local_calls),
                    }),
                ],
                cache: Arc::new(SearchCache::default()),
            },
        };

        let emitter = Arc::new(RecordingEmitter::default());
        let call = make_call("gpt-6.2-sol", Arc::clone(&emitter));
        let req_payload = call.payload.clone();
        let output = tool.handle(call).await.expect("Google 429 时应回退 Brave");

        assert_eq!(local_calls.load(Ordering::SeqCst), 1);
        let payload = output
            .post_tool_use_response("call-1", &req_payload)
            .expect("json response");
        assert_eq!(payload["provider"], "brave");
        assert_eq!(payload["results"][0]["source"], "brave");

        let completed = emitter.completed.lock().expect("lock");
        let ExtensionTurnItem::WebSearch(item) = &completed[0] else {
            panic!("expected WebSearch item");
        };
        assert_eq!(item.provider.as_deref(), Some("brave"));
        server.verify().await;
    }

    #[test]
    fn command_action_reports_queries_and_navigation_detail() {
        let cases = [
            (
                r#"{"image_query":[{"q":"waterfalls"},{"q":"mountains"}]}"#,
                WebSearchAction::Search {
                    query: None,
                    queries: Some(vec!["waterfalls".to_string(), "mountains".to_string()]),
                },
            ),
            (
                r#"{"open":[{"ref_id":"https://example.com/docs"}]}"#,
                WebSearchAction::OpenPage {
                    url: Some("https://example.com/docs".to_string()),
                },
            ),
            (
                r#"{"find":[{"ref_id":"https://example.com/docs","pattern":"install"}]}"#,
                WebSearchAction::FindInPage {
                    url: Some("https://example.com/docs".to_string()),
                    pattern: Some("install".to_string()),
                },
            ),
            (
                r#"{"find":[{"ref_id":"turn0search0","pattern":"install"}]}"#,
                WebSearchAction::FindInPage {
                    url: None,
                    pattern: Some("install".to_string()),
                },
            ),
            (
                r#"{"open":[{"ref_id":"turn0search0"}]}"#,
                WebSearchAction::Other,
            ),
        ];

        for (arguments, expected) in cases {
            let commands: SearchCommands =
                serde_json::from_str(arguments).expect("valid search command arguments");
            assert_eq!(command_action(&commands), expected);
        }
    }

}
