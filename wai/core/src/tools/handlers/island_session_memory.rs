//! 侧聊的会话记忆:session_memory_read、session_memory_note、session_memory_organize。
//! 落在 `~/.wai/evolve/sidechats/<线程 id>/`:`memory.json` 是真相源,`memory.md` 是渲染给人看的视图。
//! 格式与岛上的 `SidechatMemoryStore` 一致,岛的收尾整理也读写这两份文件。

use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::Mutex;

use serde::Deserialize;
use serde::Serialize;
use serde_json::Value as JsonValue;

use super::island_common::Args;
use super::island_common::Caller;
use super::island_common::IslandGroup;
use super::island_common::IslandResult;
use super::island_common::wai_home;
use super::island_memory::short_time;

pub(crate) const SPECS: &str = include_str!("island_specs/session_memory.json");

const ONLY_SIDE: &str = "会话记忆只属于侧聊与 wai-worker;主会话的长期内容写进共享记忆(remember)。";
/// 单条笔记或结论的字数上限,与每类最多保留的条数(超出丢最旧的)。
const ENTRY_CAP: usize = 600;
const LIST_CAP: usize = 80;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct Entry {
    pub(crate) text: String,
    pub(crate) at: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct Alignment {
    pub(crate) synced: Vec<String>,
    pub(crate) local: Vec<String>,
    pub(crate) open: Vec<String>,
    pub(crate) at: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct SidechatMemory {
    pub(crate) thread: String,
    pub(crate) title: String,
    pub(crate) updated_at: String,
    pub(crate) notes: Vec<Entry>,
    pub(crate) conclusions: Vec<Entry>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) alignment: Option<Alignment>,
    pub(crate) wrapped_turns: i64,
}

impl SidechatMemory {
    fn new(thread: &str, title: &str) -> Self {
        Self {
            thread: thread.to_string(),
            title: title.to_string(),
            updated_at: String::new(),
            notes: Vec::new(),
            conclusions: Vec::new(),
            alignment: None,
            wrapped_turns: 0,
        }
    }
}

pub(crate) struct SidechatMemoryStore {
    root: PathBuf,
}

impl SidechatMemoryStore {
    pub(crate) fn default_store() -> Self {
        Self {
            root: wai_core_skills::learned_data_dir(&wai_home(), "sidechats"),
        }
    }

    #[cfg(test)]
    pub(crate) fn at(root: PathBuf) -> Self {
        Self { root }
    }

    fn dir(&self, thread: &str) -> PathBuf {
        self.root.join(thread)
    }

    pub(crate) fn load(&self, thread: &str) -> Option<SidechatMemory> {
        let data = std::fs::read(self.dir(thread).join("memory.json")).ok()?;
        serde_json::from_slice(&data).ok()
    }

    fn save(&self, memory: &mut SidechatMemory) {
        memory.updated_at = now();
        let dir = self.dir(&memory.thread);
        let _ = std::fs::create_dir_all(&dir);
        if let Ok(value) = serde_json::to_value(&*memory)
            && let Ok(data) = serde_json::to_vec_pretty(&sorted(value))
        {
            write_atomic(&dir.join("memory.json"), &data);
        }
        write_atomic(&dir.join("memory.md"), render(memory).as_bytes());
    }

    pub(crate) fn append(
        &self,
        thread: &str,
        title: &str,
        notes: &[String],
        conclusions: &[String],
    ) -> SidechatMemory {
        let mut m = self
            .load(thread)
            .unwrap_or_else(|| SidechatMemory::new(thread, title));
        m.title = title.to_string();
        let at = now();
        let add = |list: &mut Vec<Entry>, items: &[String]| {
            list.extend(clean(items).into_iter().map(|text| Entry {
                text,
                at: at.clone(),
            }));
            keep_last(list, LIST_CAP);
        };
        add(&mut m.notes, notes);
        add(&mut m.conclusions, conclusions);
        self.save(&mut m);
        m
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn organize(
        &self,
        thread: &str,
        title: &str,
        notes: &[String],
        conclusions: &[String],
        synced: &[String],
        local: &[String],
        open: &[String],
        keep: impl Fn(&Entry) -> bool,
    ) -> SidechatMemory {
        let mut m = self
            .load(thread)
            .unwrap_or_else(|| SidechatMemory::new(thread, title));
        m.title = title.to_string();
        let at = now();
        // 要留住的旧条目接在后面(见 `IslandSessionMemory::noted_by_live_chat`)。
        let rewrite = |old: &[Entry], items: &[String]| {
            let mut list: Vec<Entry> = clean(items)
                .into_iter()
                .map(|text| Entry {
                    text,
                    at: at.clone(),
                })
                .collect();
            let kept: Vec<Entry> = old
                .iter()
                .filter(|e| keep(e) && !list.iter().any(|new| new.text == e.text))
                .cloned()
                .collect();
            list.extend(kept);
            keep_last(&mut list, LIST_CAP);
            list
        };
        m.notes = rewrite(&m.notes, notes);
        m.conclusions = rewrite(&m.conclusions, conclusions);
        m.alignment = Some(Alignment {
            synced: clean(synced),
            local: clean(local),
            open: clean(open),
            at: at.clone(),
        });
        self.save(&mut m);
        m
    }
}

fn keep_last<T>(list: &mut Vec<T>, cap: usize) {
    if list.len() > cap {
        list.drain(..list.len() - cap);
    }
}

fn clean(items: &[String]) -> Vec<String> {
    items
        .iter()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .map(|s| {
            if s.chars().count() > ENTRY_CAP {
                format!("{}…", s.chars().take(ENTRY_CAP).collect::<String>())
            } else {
                s
            }
        })
        .collect()
}

fn sorted(value: JsonValue) -> JsonValue {
    match value {
        JsonValue::Object(map) => {
            let mut pairs: Vec<(String, JsonValue)> =
                map.into_iter().map(|(k, v)| (k, sorted(v))).collect();
            pairs.sort_by(|a, b| a.0.cmp(&b.0));
            JsonValue::Object(pairs.into_iter().collect())
        }
        JsonValue::Array(items) => JsonValue::Array(items.into_iter().map(sorted).collect()),
        other => other,
    }
}

fn write_atomic(path: &std::path::Path, data: &[u8]) {
    let tmp = path.with_extension("tmp");
    if std::fs::write(&tmp, data).is_ok() {
        let _ = std::fs::rename(&tmp, path);
    }
}

/// 本地时区的 ISO 8601,不带小数秒,与岛上的写法一致。
fn now() -> String {
    chrono::Local::now()
        .format("%Y-%m-%dT%H:%M:%S%:z")
        .to_string()
}

pub(crate) fn render(m: &SidechatMemory) -> String {
    fn list(items: &[String]) -> String {
        if items.is_empty() {
            "(暂无)".to_string()
        } else {
            items
                .iter()
                .map(|s| format!("- {s}"))
                .collect::<Vec<_>>()
                .join("\n")
        }
    }
    fn entries(items: &[Entry]) -> String {
        let lines: Vec<String> = items
            .iter()
            .map(|e| format!("{}({})", e.text, short_time(&e.at, false)))
            .collect();
        list(&lines)
    }
    let mut out = format!("# 侧聊「{}」的会话记忆\n\n", m.title);
    out += &format!(
        "线程 {},更新于 {}。\n\n",
        m.thread,
        short_time(&m.updated_at, true)
    );
    out += &format!("## 工作笔记\n\n{}\n\n", entries(&m.notes));
    out += &format!("## 结论\n\n{}\n\n", entries(&m.conclusions));
    out += "## 对齐总结\n\n";
    match &m.alignment {
        Some(a) => {
            out += &format!("整理于 {}。\n\n", short_time(&a.at, true));
            out += &format!("### 已写入共享记忆\n\n{}\n\n", list(&a.synced));
            out += &format!("### 只留在本侧聊\n\n{}\n\n", list(&a.local));
            out += &format!("### 还没定的\n\n{}\n", list(&a.open));
        }
        None => out += "还没有整理过。\n",
    }
    out
}

pub(crate) struct IslandSessionMemory {
    store: SidechatMemoryStore,
    /// 收尾整理分身自己写过的条目。
    written: Mutex<HashSet<String>>,
}

impl IslandSessionMemory {
    pub(crate) fn new() -> Self {
        Self {
            store: SidechatMemoryStore::default_store(),
            written: Mutex::default(),
        }
    }

    #[cfg(test)]
    pub(crate) fn with_store(store: SidechatMemoryStore) -> Self {
        Self {
            store,
            written: Mutex::default(),
        }
    }

    fn remember_written(&self, items: &[String]) {
        if let Ok(mut written) = self.written.lock() {
            written.extend(clean(items));
        }
    }

    /// 整理在分身里跑,原侧聊可能同时还在聊:分身起来之后记下的、又不是分身自己写的,
    /// 不在它的视野里,整份重写时要留住。
    fn noted_by_live_chat(&self, entry: &Entry, caller: &Caller) -> bool {
        caller.wrapup.as_ref().is_some_and(|fork| {
            entry.at >= fork.since
                && self
                    .written
                    .lock()
                    .is_ok_and(|written| !written.contains(&entry.text))
        })
    }
}

#[async_trait::async_trait]
impl IslandGroup for IslandSessionMemory {
    async fn call(&self, name: &str, args: &JsonValue, caller: &Caller) -> IslandResult {
        // 调用方必须是有线程的侧聊或 wai-worker。
        if !caller.has_session_memory() || caller.thread.is_empty() {
            return Err(ONLY_SIDE.to_string());
        }
        let a = Args(args);
        let title = caller.title().await;
        let (thread, title) = (caller.thread.as_str(), title.as_str());
        match name {
            "session_memory_read" => Ok(match self.store.load(thread) {
                Some(m) => render(&m),
                None => "这条侧聊还没有会话记忆。".to_string(),
            }),
            "session_memory_note" => {
                let (notes, conclusions) = (a.list("notes"), a.list("conclusions"));
                if notes
                    .iter()
                    .chain(conclusions.iter())
                    .all(|s| s.trim().is_empty())
                {
                    return Err("notes 和 conclusions 至少给一条。".to_string());
                }
                self.remember_written(&notes);
                self.remember_written(&conclusions);
                let m = self.store.append(thread, title, &notes, &conclusions);
                Ok(format!(
                    "已记下。会话记忆现有笔记 {} 条、结论 {} 条。",
                    m.notes.len(),
                    m.conclusions.len()
                ))
            }
            "session_memory_organize" => {
                let (notes, conclusions) = (a.list("notes"), a.list("conclusions"));
                let m = self.store.organize(
                    thread,
                    title,
                    &notes,
                    &conclusions,
                    &a.list("synced"),
                    &a.list("local"),
                    &a.list("open"),
                    |entry| self.noted_by_live_chat(entry, caller),
                );
                self.remember_written(&notes);
                self.remember_written(&conclusions);
                Ok(format!(
                    "会话记忆已整理:笔记 {} 条、结论 {} 条,对齐总结已写。",
                    m.notes.len(),
                    m.conclusions.len()
                ))
            }
            _ => Err(format!("未知工具：{name}")),
        }
    }
}
