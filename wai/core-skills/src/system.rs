pub(crate) use wai_skills::install_system_skills;
pub(crate) use wai_skills::skills_root_dir;
pub(crate) use wai_skills::system_cache_root_dir;

use wai_utils_absolute_path::AbsolutePathBuf;

pub(crate) fn uninstall_system_skills(codex_home: &AbsolutePathBuf) {
    let _ = std::fs::remove_dir_all(system_cache_root_dir(codex_home));
}
