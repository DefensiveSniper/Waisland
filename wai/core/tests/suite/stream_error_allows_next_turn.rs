use core_test_support::responses::ev_completed;
use core_test_support::responses::ev_response_created;
use core_test_support::responses::sse;
use core_test_support::skip_if_no_network;
use core_test_support::test_codex::TestCodex;
use core_test_support::test_codex::test_codex;
use core_test_support::wait_for_event;
use wai_model_provider_info::ModelProviderInfo;
use wai_model_provider_info::WireApi;
use wai_protocol::protocol::EventMsg;
use wai_protocol::protocol::Op;
use wai_protocol::user_input::UserInput;
use wiremock::Mock;
use wiremock::MockServer;
use wiremock::ResponseTemplate;
use wiremock::matchers::body_string_contains;
use wiremock::matchers::method;
use wiremock::matchers::path;

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn continue_after_stream_error() {
    skip_if_no_network!();

    let server = MockServer::start().await;

    let fail = ResponseTemplate::new(500)
        .insert_header("content-type", "application/json")
        .set_body_string(
            serde_json::json!({
                "error": {"type": "bad_request", "message": "synthetic client error"}
            })
            .to_string(),
        );

    // The provider below disables request retries (request_max_retries = 0),
    // so the failing request should only occur once.
    Mock::given(method("POST"))
        .and(path("/v1/responses"))
        .and(body_string_contains("first message"))
        .respond_with(fail)
        .up_to_n_times(2)
        .mount(&server)
        .await;

    let ok = ResponseTemplate::new(200)
        .insert_header("content-type", "text/event-stream")
        .set_body_raw(
            sse(vec![
                ev_response_created("resp_ok2"),
                ev_completed("resp_ok2"),
            ]),
            "text/event-stream",
        );

    Mock::given(method("POST"))
        .and(path("/v1/responses"))
        .and(body_string_contains("follow up"))
        .respond_with(ok)
        .expect(1)
        .mount(&server)
        .await;

    // Configure a provider that uses the Responses API and points at our mock
    // server. Use an existing env var (PATH) to satisfy the auth plumbing
    // without requiring a real secret.
    let provider = ModelProviderInfo {
        name: "mock-openai".into(),
        base_url: Some(format!("{}/v1", server.uri())),
        env_key: Some("PATH".into()),
        env_key_instructions: None,
        experimental_bearer_token: None,
        auth: None,
        wire_api: WireApi::Responses,
        query_params: None,
        http_headers: None,
        env_http_headers: None,
        request_max_retries: Some(1),
        stream_max_retries: Some(1),
        stream_idle_timeout_ms: Some(2_000),
        websocket_connect_timeout_ms: None,
        requires_openai_auth: false,
        supports_websockets: false,
    };

    let TestCodex { codex, .. } = test_codex()
        .with_config(move |config| {
            config.base_instructions = Some("You are a helpful assistant".to_string());
            config.model_provider = provider;
        })
        .build(&server)
        .await
        .unwrap();

    codex
        .submit(Op::UserInput {
            environments: None,
            items: vec![UserInput::Text {
                text: "first message".into(),
                text_elements: Vec::new(),
            }],
            final_output_json_schema: None,
            responsesapi_client_metadata: None,
            additional_context: Default::default(),
            thread_settings: Default::default(),
        })
        .await
        .unwrap();

    // Expect an Error followed by TurnComplete so the session is released.
    wait_for_event(&codex, |ev| matches!(ev, EventMsg::Error(_))).await;

    wait_for_event(&codex, |ev| matches!(ev, EventMsg::TurnComplete(_))).await;

    // 2) Second turn: now send another prompt that should succeed using the
    // mock server SSE stream. If the agent failed to clear the running task on
    // error above, this submission would be rejected/queued indefinitely.
    codex
        .submit(Op::UserInput {
            environments: None,
            items: vec![UserInput::Text {
                text: "follow up".into(),
                text_elements: Vec::new(),
            }],
            final_output_json_schema: None,
            responsesapi_client_metadata: None,
            additional_context: Default::default(),
            thread_settings: Default::default(),
        })
        .await
        .unwrap();

    wait_for_event(&codex, |ev| matches!(ev, EventMsg::TurnComplete(_))).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn only_successful_job_tell_user_ends_sampling() -> anyhow::Result<()> {
    use serde_json::json;
    use wai_features::Feature;

    skip_if_no_network!(Ok(()));
    for (wire, lane, text, terminal) in [
        (WireApi::Responses, "job", "result", true),
        (WireApi::Responses, "job", "dropped stream", true),
        (WireApi::Chat, "job", "result", true),
        (WireApi::Chat, "job", "  ", false),
        (WireApi::Chat, "main", "result", false),
    ] {
        let server = MockServer::start().await;
        let mut builder = test_codex().with_config(move |config| {
            config.model_provider.wire_api = wire;
            config.model_provider.stream_max_retries = Some(1);
            config.island_lane = Some(lane.into());
            config.island_job_id = (lane == "job").then(|| "digest".into());
            config.features.enable(Feature::IslandNotify).unwrap();
        });
        let test = builder.build(&server).await?;
        let args = json!({"text": text}).to_string();
        let (endpoint, replies) = if wire == WireApi::Responses {
            let mut events = vec![
                ev_response_created("job"),
                core_test_support::responses::ev_function_call("notify", "tell_user", &args),
            ];
            if text != "dropped stream" {
                events.push(ev_completed("job"));
            }
            ("/v1/responses", vec![sse(events)])
        } else {
            let call = json!({"choices": [{"finish_reason": "tool_calls", "delta": {"tool_calls": [{
                "index": 0, "id": "notify", "type": "function",
                "function": {"name": "tell_user", "arguments": args}
            }]}}]});
            let blank = json!({"choices": [{"delta": {}, "finish_reason": "stop"}]});
            let done =
                json!({"choices": [{"delta": {"content": "done"}, "finish_reason": "stop"}]});
            let stream = |chunk| format!("data: {chunk}\n\ndata: [DONE]\n\n");
            let mut replies = vec![stream(call)];
            if !terminal {
                replies.push(stream(done.clone()));
            }
            // 下一轮未提交结果，即使上轮已提交，也必须对空输出重试。
            replies.extend([stream(blank), stream(done)]);
            ("/v1/chat/completions", replies)
        };
        for body in replies {
            Mock::given(method("POST"))
                .and(path(endpoint))
                .respond_with(core_test_support::responses::sse_response(body))
                .up_to_n_times(1)
                .expect(1)
                .mount(&server)
                .await;
        }
        test.codex
            .submit(Op::UserInput {
                environments: None,
                items: vec![UserInput::Text {
                    text: "submit result".into(),
                    text_elements: Vec::new(),
                }],
                final_output_json_schema: None,
                responsesapi_client_metadata: None,
                additional_context: Default::default(),
                thread_settings: Default::default(),
            })
            .await?;
        let event = wait_for_event(&test.codex, |ev| {
            matches!(ev, EventMsg::Error(_) | EventMsg::TurnComplete(_))
        })
        .await;
        assert!(matches!(event, EventMsg::TurnComplete(_)), "{event:?}");
        let requests = server.received_requests().await.unwrap();
        let count = requests.iter().filter(|r| r.url.path() == endpoint).count();
        assert_eq!(count, if terminal { 1 } else { 2 }, "{lane} {text:?}");
        if wire == WireApi::Chat {
            test.submit_turn("next turn").await?;
        }
    }
    Ok(())
}
