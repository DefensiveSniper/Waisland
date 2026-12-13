//! Append-only JSONL episode 存储 —— 贴 rollout-trace 的「先观察后解释」哲学,
//! 无数据库依赖。真实系统的并发去重(claim/lease)沿用 `wai/memories` 的机制,
//! 不在本层。

use std::fs;
use std::fs::File;
use std::fs::OpenOptions;
use std::io::BufRead;
use std::io::BufReader;
use std::io::Write;
use std::path::Path;
use std::path::PathBuf;

use anyhow::Context;
use anyhow::Result;

use crate::model::Episode;

/// `<root>/episodes.jsonl` 的读写。
pub struct EpisodeStore {
    path: PathBuf,
}

impl EpisodeStore {
    pub fn new(root: &Path) -> Self {
        Self {
            path: root.join("episodes.jsonl"),
        }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// 追加一条 episode(每行一个 JSON)。
    pub fn append(&self, ep: &Episode) -> Result<()> {
        if let Some(dir) = self.path.parent() {
            fs::create_dir_all(dir)?;
        }
        let mut file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&self.path)?;
        let line = serde_json::to_string(ep).context("serialize episode")?;
        writeln!(file, "{line}")?;
        Ok(())
    }

    /// 读回全部 episode(跳过空行;坏行报错附行内容)。
    pub fn load_all(&self) -> Result<Vec<Episode>> {
        if !self.path.exists() {
            return Ok(Vec::new());
        }
        let file = File::open(&self.path)?;
        let mut out = Vec::new();
        for line in BufReader::new(file).lines() {
            let line = line?;
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let ep: Episode = serde_json::from_str(trimmed).context("parse episode line")?;
            out.push(ep);
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::Outcome;
    use crate::model::sample_episode;
    use pretty_assertions::assert_eq;

    #[test]
    fn append_then_load_roundtrips() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let store = EpisodeStore::new(dir.path());

        let a = sample_episode(Outcome::StruggleSuccess, 3, 2, true);
        let b = sample_episode(Outcome::CleanSuccess, 0, 0, true);
        store.append(&a)?;
        store.append(&b)?;

        let loaded = store.load_all()?;
        assert_eq!(loaded.len(), 2);
        assert_eq!(loaded[0], a);
        assert_eq!(loaded[1], b);
        Ok(())
    }
}
