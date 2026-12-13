use crate::config::Config;
pub use wai_rollout::ARCHIVED_SESSIONS_SUBDIR;
pub use wai_rollout::Cursor;
pub use wai_rollout::INTERACTIVE_SESSION_SOURCES;
pub use wai_rollout::RolloutRecorder;
pub use wai_rollout::RolloutRecorderParams;
pub use wai_rollout::SESSIONS_SUBDIR;
pub use wai_rollout::SessionMeta;
pub use wai_rollout::SortDirection;
pub use wai_rollout::ThreadItem;
pub use wai_rollout::ThreadSortKey;
pub use wai_rollout::ThreadsPage;
pub use wai_rollout::append_thread_name;
pub use wai_rollout::find_archived_thread_path_by_id_str;
#[deprecated(note = "use find_thread_path_by_id_str")]
pub use wai_rollout::find_conversation_path_by_id_str;
pub use wai_rollout::find_thread_meta_by_name_str;
pub use wai_rollout::find_thread_name_by_id;
pub use wai_rollout::find_thread_names_by_ids;
pub use wai_rollout::find_thread_path_by_id_str;
pub use wai_rollout::parse_cursor;
pub use wai_rollout::read_head_for_summary;
pub use wai_rollout::read_session_meta_line;
pub use wai_rollout::rollout_date_parts;

impl wai_rollout::RolloutConfigView for Config {
    fn codex_home(&self) -> &std::path::Path {
        self.codex_home.as_path()
    }

    fn sqlite_home(&self) -> &std::path::Path {
        self.sqlite_home.as_path()
    }

    fn cwd(&self) -> &std::path::Path {
        self.cwd.as_path()
    }

    fn model_provider_id(&self) -> &str {
        self.model_provider_id.as_str()
    }

    fn generate_memories(&self) -> bool {
        self.memories.generate_memories
    }

    fn originator_override(&self) -> Option<&str> {
        (self.island_lane.as_deref() == Some("job")).then_some("wai-island-job")
    }
}

pub(crate) mod list {
    pub use wai_rollout::find_thread_path_by_id_str;
}

#[cfg(test)]
pub(crate) mod recorder {
    pub use wai_rollout::RolloutRecorder;
}

pub(crate) use crate::session_rollout_init_error::map_session_init_error;

pub(crate) mod truncation {
    pub(crate) use crate::thread_rollout_truncation::*;
}
