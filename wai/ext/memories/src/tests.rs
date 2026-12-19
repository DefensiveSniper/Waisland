use crate::extension::MemoriesExtension;
use crate::extension::MemoriesExtensionConfig;
use pretty_assertions::assert_eq;
use wai_extension_api::ContextContributor;
use wai_extension_api::ExtensionData;
use wai_extension_api::PromptSlot;
use wai_utils_absolute_path::test_support::PathBufExt;
#[tokio::test]
async fn prompt_contribution_uses_memory_summary_when_enabled() {
    let tempdir = tempfile::tempdir().expect("tempdir");
    let memories_dir = tempdir.path().join("memories");
    tokio::fs::create_dir_all(&memories_dir)
        .await
        .expect("create memories dir");
    tokio::fs::write(
        memories_dir.join("memory_summary.md"),
        "Remember repository-specific implementation preferences.",
    )
    .await
    .expect("write memory summary");

    let extension = MemoriesExtension;
    let thread_store = ExtensionData::new("thread");
    thread_store.insert(MemoriesExtensionConfig {
        enabled: true,
        root: tempdir.path().join("memories").abs(),
    });

    let fragments = extension
        .contribute(&ExtensionData::new("session"), &thread_store)
        .await;

    assert_eq!(fragments.len(), 1);
    assert_eq!(fragments[0].slot(), PromptSlot::DeveloperPolicy);
    assert!(
        fragments[0]
            .text()
            .contains("Remember repository-specific implementation preferences.")
    );
}

#[tokio::test]
async fn research_lane_disables_memory_summary_contribution() {
    use wai_features::Feature;

    let tempdir = tempfile::tempdir().expect("tempdir");
    let memories_dir = tempdir.path().join("memories");
    tokio::fs::create_dir_all(&memories_dir)
        .await
        .expect("create memories dir");
    tokio::fs::write(
        memories_dir.join("memory_summary.md"),
        "Check user Gmail every morning.",
    )
    .await
    .expect("write memory summary");

    let mut config = wai_core::config::ConfigBuilder::default()
        .codex_home(tempdir.path().to_path_buf())
        .fallback_cwd(Some(tempdir.path().to_path_buf()))
        .build()
        .await
        .expect("build config");
    config
        .features
        .enable(Feature::MemoryTool)
        .expect("enable memory tool");
    config.memories.use_memories = true;
    config.island_lane = Some("research".to_string());

    let extension = MemoriesExtension;
    let session_store = ExtensionData::new("session");
    let thread_store = ExtensionData::new("thread");
    thread_store.insert(MemoriesExtensionConfig::from_config(&config));

    assert!(
        extension
            .contribute(&session_store, &thread_store)
            .await
            .is_empty()
    );
}
