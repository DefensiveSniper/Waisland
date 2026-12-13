use wai_analytics::AnalyticsEventsClient;
use wai_analytics::MemoryExtractionFact;
use wai_core::CodexThread;
use wai_core::ModelClient;
use wai_core::NewThread;
use wai_core::Prompt;
use wai_core::ResponseEvent;
use wai_core::StartThreadOptions;
use wai_core::ThreadManager;
use wai_core::config::Config;
use wai_core::content_items_to_text;
use wai_core::resolve_installation_id;
use wai_features::Feature;
use wai_login::AuthManager;
use wai_protocol::SessionId;
use wai_protocol::ThreadId;
use wai_protocol::config_types::ReasoningSummary;
use wai_protocol::openai_models::ModelInfo;
use wai_protocol::openai_models::ReasoningEffort;
use wai_protocol::protocol::InitialHistory;
use wai_protocol::protocol::InternalSessionSource;
use wai_protocol::protocol::Op;
use wai_protocol::protocol::SessionSource;
use wai_protocol::protocol::ThreadSource;
use wai_protocol::protocol::TokenUsage;
use wai_protocol::user_input::UserInput;
use wai_rollout_trace::InferenceTraceContext;
use wai_state::StateRuntime;
use futures::StreamExt;
use std::sync::Arc;
use std::time::Duration;

pub(crate) struct SpawnedConsolidationAgent {
    pub(crate) thread_id: ThreadId,
    pub(crate) thread: Arc<CodexThread>,
}

#[derive(Clone, Debug)]
pub(crate) struct StageOneRequestContext {
    pub(crate) model_info: ModelInfo,
    pub(crate) reasoning_effort: Option<ReasoningEffort>,
    pub(crate) reasoning_summary: ReasoningSummary,
    pub(crate) service_tier: Option<String>,
    pub(crate) turn_metadata_header: Option<String>,
}

pub(crate) struct MemoryStartupContext {
    thread_id: ThreadId,
    thread: Arc<CodexThread>,
    thread_manager: Arc<ThreadManager>,
    auth_manager: Arc<AuthManager>,
    analytics_events_client: Option<AnalyticsEventsClient>,
}

impl MemoryStartupContext {
    pub(crate) fn new(
        thread_manager: Arc<ThreadManager>,
        auth_manager: Arc<AuthManager>,
        thread_id: ThreadId,
        thread: Arc<CodexThread>,
    ) -> Self {
        let analytics_events_client = thread_manager.analytics_events_client();
        Self {
            thread_id,
            thread,
            thread_manager,
            auth_manager,
            analytics_events_client,
        }
    }

    pub(crate) fn thread_id(&self) -> ThreadId {
        self.thread_id
    }

    pub(crate) fn state_db(&self) -> Option<Arc<StateRuntime>> {
        self.thread.state_db()
    }

    /// 记忆抽取结局落 kernel-facts;analytics 不可用时跳过。
    pub(crate) fn track_memory_extraction(&self, fact: MemoryExtractionFact) {
        if let Some(client) = &self.analytics_events_client {
            client.track_memory_extraction(fact);
        }
    }

    pub(crate) async fn stage_one_request_context(
        &self,
        config: &Config,
        model_name: &str,
        reasoning_effort: ReasoningEffort,
    ) -> StageOneRequestContext {
        let config_snapshot = self.thread.config_snapshot().await;
        let model_info = self
            .thread_manager
            .get_models_manager()
            .get_model_info(model_name, &config.to_models_manager_config())
            .await;
        let turn_metadata_header =
            wai_core::build_turn_metadata_header(&config.cwd, /*sandbox*/ None).await;
        let reasoning_summary = config
            .model_reasoning_summary
            .unwrap_or(model_info.default_reasoning_summary);

        StageOneRequestContext {
            model_info,
            reasoning_effort: Some(reasoning_effort),
            reasoning_summary,
            service_tier: config_snapshot.service_tier,
            turn_metadata_header,
        }
    }

    pub(crate) async fn stream_stage_one_prompt(
        &self,
        config: &Config,
        prompt: &Prompt,
        context: &StageOneRequestContext,
    ) -> anyhow::Result<(String, Option<TokenUsage>)> {
        let installation_id = resolve_installation_id(&config.codex_home).await?;
        let config_snapshot = self.thread.config_snapshot().await;
        let session_source = config_snapshot.session_source;
        let provider = crate::memory_provider(config)
            .map(|(_, provider)| provider)
            .unwrap_or(&config.model_provider)
            .clone();
        let model_client = ModelClient::new(
            Some(Arc::clone(&self.auth_manager)),
            SessionId::from(self.thread_id), // We use thread_id to detach this query from the foreground user session.
            self.thread_id,
            installation_id,
            provider,
            session_source,
            config_snapshot.parent_thread_id,
            config.model_verbosity,
            config.features.enabled(Feature::EnableRequestCompression),
            /*beta_features_header*/ None,
            /*attestation_provider*/ None,
        );

        let mut client_session = model_client.new_session();
        let mut stream = client_session
            .stream(
                prompt,
                &context.model_info,
                context.reasoning_effort.clone(),
                context.reasoning_summary,
                context.service_tier.clone(),
                context.turn_metadata_header.as_deref(),
                &InferenceTraceContext::disabled(),
            )
            .await?;

        let mut result = String::new();
        let mut token_usage = None;
        while let Some(message) = stream.next().await.transpose()? {
            match message {
                ResponseEvent::OutputTextDelta { delta, .. } => result.push_str(&delta),
                ResponseEvent::OutputItemDone(item) => {
                    if result.is_empty()
                        && let wai_protocol::models::ResponseItem::Message { content, .. } = item
                        && let Some(text) = content_items_to_text(&content)
                    {
                        result.push_str(&text);
                    }
                }
                ResponseEvent::Completed {
                    token_usage: usage, ..
                } => {
                    token_usage = usage;
                    break;
                }
                _ => {}
            }
        }

        Ok((result, token_usage))
    }

    pub(crate) async fn spawn_consolidation_agent(
        &self,
        config: Config,
        prompt: Vec<UserInput>,
    ) -> anyhow::Result<SpawnedConsolidationAgent> {
        let environments = self
            .thread_manager
            .default_environment_selections(&config.cwd);
        let NewThread {
            thread_id, thread, ..
        } = self
            .thread_manager
            .start_thread_with_options(StartThreadOptions {
                config,
                initial_history: InitialHistory::New,
                session_source: Some(SessionSource::Internal(
                    InternalSessionSource::MemoryConsolidation,
                )),
                thread_source: Some(ThreadSource::MemoryConsolidation),
                dynamic_tools: Vec::new(),
                environments,
            })
            .await?;

        // Let app-server clients (the evolve background script) see the agent's steps; the
        // thread itself stays ephemeral, so nothing is written to disk or fed back into memories.
        self.thread_manager.announce_thread_created(thread_id);
        let agent = SpawnedConsolidationAgent { thread_id, thread };
        if let Err(err) = agent
            .thread
            .submit(Op::UserInput {
                items: prompt,
                environments: None,
                final_output_json_schema: None,
                responsesapi_client_metadata: None,
                additional_context: Default::default(),
                thread_settings: Default::default(),
            })
            .await
        {
            if let Err(shutdown_err) = self.shutdown_consolidation_agent(agent).await {
                tracing::warn!(
                    "failed to shut down consolidation agent after submit error: {shutdown_err}"
                );
            }
            return Err(err.into());
        }

        Ok(agent)
    }

    pub(crate) async fn shutdown_consolidation_agent(
        &self,
        agent: SpawnedConsolidationAgent,
    ) -> anyhow::Result<()> {
        let SpawnedConsolidationAgent { thread_id, thread } = agent;
        let thread = self
            .thread_manager
            .remove_thread(&thread_id)
            .await
            .unwrap_or(thread);

        tokio::time::timeout(Duration::from_secs(10), thread.shutdown_and_wait())
            .await
            .map_err(|_| {
                anyhow::anyhow!("memory consolidation agent {thread_id} shutdown timed out")
            })??;

        Ok(())
    }
}
