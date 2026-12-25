use std::io::Write;
use std::os::unix::fs::DirBuilderExt;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::path::PathBuf;

#[derive(Clone, Debug)]
pub(super) struct StepHistory {
    file: PathBuf,
    pub(super) owner_id: String,
}

impl StepHistory {
    pub(super) fn at(rollout: &Path, turn: &str, owner_id: String) -> Option<Self> {
        Some(Self {
            file: wai_rollout::plain_rollout_path(rollout)
                .with_extension("computer")
                .join(turn_file(turn)?),
            owner_id,
        })
    }

    // 状态树和截图可能包含私人内容，仅当前用户可进入目录。
    pub(super) fn directory(&self) -> std::io::Result<&Path> {
        let dir = self.file.parent().ok_or(std::io::ErrorKind::InvalidInput)?;
        std::fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir)?;
        Ok(dir)
    }

    // 动作执行锁保证同一进程按完成顺序追加，回放逐行读取。
    pub(super) fn append(&self, body: &str) -> std::io::Result<()> {
        self.directory()?;
        let mut file = std::fs::OpenOptions::new()
            .append(true)
            .create(true)
            .mode(0o600)
            .open(&self.file)?;
        file.write_all(format!("{body}\n").as_bytes())
    }
}

// 轮次 ID 来自历史文件，限制为单个路径组件。
fn turn_file(turn: &str) -> Option<String> {
    (!turn.is_empty()
        && turn
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_')))
    .then(|| format!("{turn}.steps"))
}

/// 按分叉快照筛选轮次，所有记录与图片就绪后一起发布。
pub(crate) fn fork_computer_steps(
    source_file: &Path,
    target_file: &Path,
    source: wai_protocol::ThreadId,
    target: wai_protocol::ThreadId,
    turns: std::collections::BTreeSet<String>,
) -> std::io::Result<()> {
    let from = wai_rollout::plain_rollout_path(source_file).with_extension("computer");
    let to = wai_rollout::plain_rollout_path(target_file).with_extension("computer");
    if turns.is_empty() || !from.try_exists()? || !from.symlink_metadata()?.is_dir() {
        return Ok(());
    }
    let parent = to.parent().ok_or(std::io::ErrorKind::InvalidInput)?;
    std::fs::create_dir_all(parent)?;
    let stage = tempfile::tempdir_in(parent)?;
    std::fs::set_permissions(
        stage.path(),
        std::os::unix::fs::PermissionsExt::from_mode(0o700),
    )?;
    let source = source.to_string();
    let target = target.to_string();
    for name in turns.iter().filter_map(|turn| turn_file(turn)) {
        let file = from.join(&name);
        if !file.try_exists()? || !file.symlink_metadata()?.is_file() {
            continue;
        }
        let mut output = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(stage.path().join(name))?;
        for line in std::fs::read_to_string(file)?.lines() {
            let Ok(mut row) = serde_json::from_str::<serde_json::Value>(line) else {
                continue;
            };
            if row["thread"] != source {
                continue;
            }
            row["thread"] = serde_json::json!(&target);
            if let Some(image) = row["imagePath"].as_str().map(Path::new) {
                // 只允许本目录的普通截图文件。
                if image.parent() == Some(Path::new(""))
                    && matches!(
                        image.extension().and_then(|ext| ext.to_str()),
                        Some("jpg" | "png")
                    )
                    && from.join(image).try_exists()?
                    && from.join(image).symlink_metadata()?.is_file()
                {
                    std::fs::copy(from.join(image), stage.path().join(image))?;
                } else {
                    row["imagePath"] = serde_json::Value::Null;
                }
            }
            writeln!(output, "{row}")?;
        }
    }
    std::fs::rename(stage.path(), to)
}

#[cfg(test)]
mod tests {
    use super::StepHistory;

    #[test]
    fn fork_survives_source_deletion_and_copies_only_inherited_turns() {
        let root = tempfile::tempdir().unwrap();
        let source = wai_protocol::ThreadId::new();
        let target = wai_protocol::ThreadId::new();
        let src = root.path().join("parent.computer");
        let dst = root.path().join("child.computer");
        std::fs::create_dir(&src).unwrap();
        let image = src.join("shot.jpg");
        std::fs::write(&image, b"shot").unwrap();
        let row = serde_json::json!({"thread":source,"imagePath":"shot.jpg","durationMs":42});
        let external =
            serde_json::json!({"thread":source,"imagePath":root.path().join("other.jpg")});
        std::fs::write(src.join("kept.steps"), format!("{row}\n{external}\n")).unwrap();
        std::fs::write(src.join("later.steps"), "later").unwrap();
        super::fork_computer_steps(
            &src.with_extension("jsonl.zst"),
            &dst.with_extension("jsonl"),
            source,
            target,
            ["kept".into()].into(),
        )
        .unwrap();
        std::fs::remove_dir_all(src).unwrap();
        let data = std::fs::read_to_string(dst.join("kept.steps")).unwrap();
        let rows: Vec<serde_json::Value> = data
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        assert_eq!(rows[0]["thread"], target.to_string());
        assert_eq!(rows[0]["durationMs"], 42);
        assert_eq!(rows[0]["imagePath"], "shot.jpg");
        assert_eq!(std::fs::read(dst.join("shot.jpg")).unwrap(), b"shot");
        assert!(rows[1]["imagePath"].is_null());
        assert!(!dst.join("later.steps").exists());
    }

    #[test]
    fn history_keeps_call_order_and_isolates_turns() {
        let root = tempfile::tempdir().unwrap();
        let open = |turn: &str| {
            StepHistory::at(&root.path().join("rollout.jsonl"), turn, "../call".into())
        };
        assert!(open("../turn").is_none());
        let first = open("turn_1").unwrap();
        first.append("one").unwrap();
        open("turn-2").unwrap().append("other").unwrap();
        open("turn_1").unwrap().append("two").unwrap();
        assert_eq!(std::fs::read_to_string(first.file).unwrap(), "one\ntwo\n");
    }
}
