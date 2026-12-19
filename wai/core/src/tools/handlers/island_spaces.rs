//! 空间:常驻在主窗口「空间」页、由 WAI 写代码维护的小网页。
//! 每个空间是 `~/.wai/spaces/<编号>/` 一个文件夹(space.json、index.html、data/、files/,state.json 只有岛写)。
//! space_create / space_list / space_update / space_delete 是文件操作,在内核里直接做;
//! space_inspect 要在离屏网页里载入,经 `island/tool/call` 交给岛。

use std::path::Path;
use std::path::PathBuf;

use chrono::DateTime;
use chrono::SecondsFormat;
use serde::Deserialize;
use serde::Serialize;
use serde_json::Value as JsonValue;
use serde_json::json;

use super::island_common::Args;
use super::island_common::Caller;
use super::island_common::IslandGroup;
use super::island_common::IslandResult;
use super::island_common::wai_home;
use super::island_jobs::JobStore;
use super::island_jobs::sort_keys;
use super::island_policy::Role;

const DEFAULT_ICON: &str = "square.on.square.dashed";
const META_FILE: &str = "space.json";
/// 空间列表里显示的图标,45×45 的 SVG,由 WAI 建空间时设计。
const ICON_FILE: &str = "icon.svg";
const MAX_ICON_BYTES: usize = 64 * 1024;

/// 图标必须是一段完整的 SVG(可带 XML 声明),不超过 64KB。
fn checked_icon(svg: Option<String>) -> Result<String, String> {
    let svg = svg.map(|s| s.trim().to_string()).unwrap_or_default();
    if svg.is_empty() {
        return Err("icon_svg 不能为空:建空间要同时设计一个 45×45 的 SVG 图标。".to_string());
    }
    let head = svg.trim_start_matches(|c: char| c == '\u{feff}');
    let opens = head.starts_with("<svg") || (head.starts_with("<?xml") && head.contains("<svg"));
    if !opens || !svg.trim_end().ends_with("</svg>") {
        return Err("icon_svg 要是一段完整的 SVG(<svg …>…</svg>)。".to_string());
    }
    if svg.len() > MAX_ICON_BYTES {
        return Err(format!("icon_svg 超过 {} KB。", MAX_ICON_BYTES / 1024));
    }
    Ok(svg)
}
/// 编号也是 `wai-space://<编号>/` 的 host,别太长。
const MAX_ID_LEN: usize = 48;

pub(crate) fn spaces_root() -> PathBuf {
    wai_home().join("spaces")
}

/// 编号只许小写英文、数字和连字符,且以字母或数字开头;不合法返回 false(挡掉 `/`、`..` 之类)。
pub(crate) fn valid_space_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= MAX_ID_LEN
        && id
            .chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
        && !id.starts_with('-')
}

/// 编号合法才拼出目录(不管它在不在)。
pub(crate) fn space_dir(root: &Path, id: &str) -> Option<PathBuf> {
    valid_space_id(id).then(|| root.join(id))
}

/// 由名称生成编号的基底:小写英文与数字保留,其余换成连字符并折叠;全是中文时用 `space`。
fn id_base(name: &str) -> String {
    let mapped: String = name
        .to_lowercase()
        .chars()
        .map(|c| {
            if c.is_ascii_lowercase() || c.is_ascii_digit() {
                c
            } else {
                '-'
            }
        })
        .collect();
    let joined = mapped
        .split('-')
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join("-");
    // 留出 `-NN` 后缀的位置。
    let short: String = joined.chars().take(MAX_ID_LEN - 4).collect();
    let short = short.trim_end_matches('-').to_string();
    if short.is_empty() {
        "space".to_string()
    } else {
        short
    }
}

fn now_rfc3339() -> String {
    chrono::Local::now().to_rfc3339_opts(SecondsFormat::Secs, false)
}

/// `space.json`。不认识的字段原样保留。
#[derive(Debug, Clone, Serialize, Deserialize)]
struct SpaceMeta {
    name: String,
    #[serde(default = "default_icon")]
    icon: String,
    #[serde(default)]
    description: String,
    #[serde(default)]
    created: String,
    #[serde(default)]
    updated: String,
    #[serde(flatten)]
    extra: serde_json::Map<String, JsonValue>,
}

fn default_icon() -> String {
    DEFAULT_ICON.to_string()
}

impl SpaceMeta {
    fn load(dir: &Path) -> Option<Self> {
        let data = std::fs::read(dir.join(META_FILE)).ok()?;
        serde_json::from_slice(&data).ok()
    }

    /// 直接写 space.json,不经同目录的临时文件:岛盯着这个文件夹,别的文件一变就整页重载。
    fn save(&self, dir: &Path) -> Result<(), String> {
        let value = serde_json::to_value(self).map_err(|e| e.to_string())?;
        let mut data = serde_json::to_vec_pretty(&sort_keys(value)).map_err(|e| e.to_string())?;
        data.push(b'\n');
        std::fs::write(dir.join(META_FILE), data).map_err(|e| format!("写 space.json 失败:{e}"))
    }

    fn updated_at(&self) -> Option<DateTime<chrono::FixedOffset>> {
        DateTime::parse_from_rfc3339(&self.updated).ok()
    }
}

pub(crate) struct IslandSpaces {
    root: PathBuf,
    trash: PathBuf,
    jobs: JobStore,
}

impl IslandSpaces {
    pub(crate) fn new() -> Self {
        Self {
            root: spaces_root(),
            trash: dirs::home_dir().unwrap_or_default().join(".Trash"),
            jobs: JobStore::default_store(),
        }
    }

    #[cfg(test)]
    pub(crate) fn at(root: PathBuf, trash: PathBuf, jobs: JobStore) -> Self {
        Self { root, trash, jobs }
    }

    /// 取参数里的编号并确认文件夹在。
    fn existing_dir(&self, a: &Args<'_>) -> Result<(String, PathBuf), String> {
        let Some(id) = a.str("id") else {
            return Err("缺 id。".to_string());
        };
        let Some(dir) = space_dir(&self.root, &id) else {
            return Err(format!(
                "编号 {id} 不合法:只能是小写英文、数字和连字符(space_list 可查)。"
            ));
        };
        if !dir.is_dir() {
            return Err(format!("没有编号为 {id} 的空间(space_list 可查)。"));
        }
        Ok((id, dir))
    }
}

#[async_trait::async_trait]
impl IslandGroup for IslandSpaces {
    async fn call(&self, name: &str, args: &JsonValue, caller: &Caller) -> IslandResult {
        let a = Args(args);
        match name {
            "space_create" => self.create(&a),
            "space_list" => Ok(self.list(
                !caller.is_child()
                    && matches!(caller.role, Some(Role::Main | Role::Side | Role::Research)),
            )),
            "space_update" => self.update(&a),
            "space_delete" => self.delete(&a),
            // 离屏载入、截图、收集报错都在岛上做。
            "space_inspect" => {
                let (id, _) = self.existing_dir(&a)?;
                caller.forward(name, &json!({ "id": id })).await
            }
            _ => Err(format!("未知工具:{name}")),
        }
    }
}

impl IslandSpaces {
    fn create(&self, a: &Args<'_>) -> IslandResult {
        let Some(name) = a.str("name") else {
            return Err("name 不能为空。".to_string());
        };
        // 图标先验,不合格就不建文件夹
        let icon_svg = checked_icon(a.raw_str("icon_svg"))?;
        std::fs::create_dir_all(&self.root).map_err(|e| format!("建空间目录失败:{e}"))?;
        // 给了编号就用它(不合法直接报错);没给按名称生成,中文名只能得到 space、space-2……
        let base = match a.str("id") {
            Some(id) if valid_space_id(&id) => id,
            Some(id) => {
                return Err(format!(
                    "编号 {id} 不合法:只能用小写英文、数字和连字符,以字母或数字开头,最长 {MAX_ID_LEN} 个字符。"
                ));
            }
            None => id_base(&name),
        };
        // create_dir 只在不存在时成功,重名就往后加数字。
        let (id, dir) = (1..1000)
            .map(|n| {
                if n == 1 {
                    base.clone()
                } else {
                    format!("{base}-{n}")
                }
            })
            .find_map(|id| {
                let dir = self.root.join(&id);
                std::fs::create_dir(&dir).ok().map(|_| (id, dir))
            })
            .ok_or_else(|| format!("建不出 {base} 的空间文件夹。"))?;
        for sub in ["data", "files"] {
            std::fs::create_dir_all(dir.join(sub)).map_err(|e| format!("建 {sub}/ 失败:{e}"))?;
        }
        let now = now_rfc3339();
        let meta = SpaceMeta {
            name: name.clone(),
            icon: default_icon(),
            description: a.str("description").unwrap_or_default(),
            created: now.clone(),
            updated: now,
            extra: serde_json::Map::new(),
        };
        meta.save(&dir)?;
        std::fs::write(dir.join(ICON_FILE), icon_svg)
            .map_err(|e| format!("写 {ICON_FILE} 失败:{e}"))?;
        let html = a
            .raw_str("html")
            .filter(|h| !h.trim().is_empty())
            .unwrap_or_else(|| skeleton_page(&name));
        std::fs::write(dir.join("index.html"), html)
            .map_err(|e| format!("写 index.html 失败:{e}"))?;
        Ok(created_text(&name, &id, &dir))
    }

    fn list(&self, include_jobs: bool) -> String {
        let all_jobs = if include_jobs {
            self.jobs.load()
        } else {
            Vec::new()
        };
        let mut spaces: Vec<(String, PathBuf, SpaceMeta)> = std::fs::read_dir(&self.root)
            .into_iter()
            .flatten()
            .filter_map(Result::ok)
            .filter_map(|entry| {
                let id = entry.file_name().to_str()?.to_string();
                let dir = space_dir(&self.root, &id)?;
                let meta = SpaceMeta::load(&dir)?;
                Some((id, dir, meta))
            })
            .collect();
        if spaces.is_empty() {
            return "还没有空间。用 space_create 新建一个。".to_string();
        }
        spaces.sort_by_key(|s| std::cmp::Reverse(s.2.updated_at()));
        let rows: Vec<JsonValue> = spaces
            .into_iter()
            .map(|(id, dir, meta)| {
                let jobs: Vec<JsonValue> = all_jobs
                    .iter()
                    .filter(|j| j.space == id)
                    .map(|j| {
                        json!({
                            "id": j.id,
                            "title": j.title,
                            "schedule": j.schedule_label(),
                            "enabled": j.enabled,
                        })
                    })
                    .collect();
                sort_keys(json!({
                    "id": id,
                    "name": meta.name,
                    "description": meta.description,
                    "icon": meta.icon,
                    "path": dir.display().to_string(),
                    "updated": meta.updated,
                    "jobs": jobs,
                }))
            })
            .collect();
        serde_json::to_string_pretty(&rows).unwrap_or_else(|_| "[]".to_string())
    }

    fn update(&self, a: &Args<'_>) -> IslandResult {
        let (id, dir) = self.existing_dir(a)?;
        let (name, description) = (a.str("name"), a.raw_str("description"));
        let icon_svg = match a.raw_str("icon_svg") {
            Some(svg) => Some(checked_icon(Some(svg))?),
            None => None,
        };
        if name.is_none() && icon_svg.is_none() && description.is_none() {
            return Err("name / icon_svg / description 至少给一个。".to_string());
        }
        if let Some(svg) = icon_svg {
            std::fs::write(dir.join(ICON_FILE), svg)
                .map_err(|e| format!("写 {ICON_FILE} 失败:{e}"))?;
        }
        let now = now_rfc3339();
        let mut meta = SpaceMeta::load(&dir).unwrap_or_else(|| SpaceMeta {
            name: id.clone(),
            icon: default_icon(),
            description: String::new(),
            created: now.clone(),
            updated: now.clone(),
            extra: serde_json::Map::new(),
        });
        if let Some(n) = name {
            meta.name = n;
        }
        if let Some(d) = description {
            meta.description = d.trim().to_string();
        }
        meta.updated = now;
        meta.save(&dir)?;
        Ok(format!("已更新空间「{}」({id})。", meta.name))
    }

    fn delete(&self, a: &Args<'_>) -> IslandResult {
        let (id, dir) = self.existing_dir(a)?;
        let name = SpaceMeta::load(&dir)
            .map(|m| m.name)
            .unwrap_or_else(|| id.clone());
        let (moved_to, removed) = self.jobs.remove_space(&id, || self.move_to_trash(&id, &dir))?;
        let jobs = if removed.is_empty() {
            "没有绑定的定时任务。".to_string()
        } else {
            let names: Vec<String> = removed
                .iter()
                .map(|j| format!("「{}」({})", j.title, j.id))
                .collect();
            format!("连带删掉了定时任务:{}。", names.join("、"))
        };
        Ok(format!(
            "已把空间「{name}」({id})移到废纸篓:{moved_to}。{jobs}"
        ))
    }

    /// 先直接改名进废纸篓(重名时加时间);改名不成(跨卷或没有权限)交给系统的 `trash` 命令。
    fn move_to_trash(&self, id: &str, dir: &Path) -> Result<String, String> {
        let mut dest = self.trash.join(id);
        if dest.exists() {
            let stamp = chrono::Local::now().format("%Y-%m-%d %H.%M.%S");
            dest = self.trash.join(format!("{id} {stamp}"));
        }
        if std::fs::rename(dir, &dest).is_ok() {
            return Ok(dest.display().to_string());
        }
        let status = std::process::Command::new("/usr/bin/trash")
            .arg(dir)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status();
        match status {
            Ok(s) if s.success() && !dir.exists() => Ok(self.trash.display().to_string()),
            _ => Err(format!(
                "没能把 {} 移到废纸篓,空间和定时任务都没动。",
                dir.display()
            )),
        }
    }
}

fn html_escape(text: &str) -> String {
    text.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
}

/// 没给 html 时的空白骨架:配色与字体取岛注入的 --wai-* 变量。
fn skeleton_page(name: &str) -> String {
    let title = html_escape(name);
    format!(
        r#"<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title}</title>
<style>
  body {{
    margin: 0;
    padding: 24px 28px;
    background: var(--wai-bg);
    color: var(--wai-fg);
    font-family: var(--wai-font);
  }}
  h1 {{ font-size: 22px; font-weight: 600; margin: 0 0 8px; }}
  p {{ color: var(--wai-muted); margin: 0; }}
  a {{ color: var(--wai-accent); }}
</style>
</head>
<body>
<h1>{title}</h1>
<p>这个空间还是空的。</p>
</body>
</html>
"#
    )
}

fn created_text(name: &str, id: &str, dir: &Path) -> String {
    let path = dir.display();
    format!(
        "已建空间「{name}」,编号 {id},目录 {path}(index.html 入口,icon.svg 是列表里的图标,data/ 放内容数据,files/ 放用户导入的文件)。

约定:
- 页面文件用平常改文件的工具直接改这个文件夹里的文件;文件一变页面自己重载。
- 内容数据放 data/;data/ 里的文件变了页面不重载,而是收到 wai:data 事件:window.addEventListener('wai:data', e => e.detail.path)。
- 相对地址可用,如 fetch('data/news.json');页面里的 http(s) 链接在应用的内置浏览器里打开。
- 要定时更新内容,用 jobs_add 并传 space: \"{id}\",任务轮只写 data/。
- 告诉用户可以点 [{name}](wai-space://{id}) 打开。
- 写完页面用 space_inspect 看渲染结果和报错。

页面里的 window.wai(岛注入):
- await wai.fetch(url, {{method, headers, body}}) → {{status, headers, text}}:不受 CORS 限制,只许 http(s),不许回环与局域网地址。
- await wai.state.get(key) / await wai.state.set(key, value):持久化的 JSON,总共不超过 1MB。
- await wai.importFiles({{types: ['mp3', 'm4a']}}) → files/ 下的相对路径数组(弹系统选文件框)。
- CSS 变量 --wai-bg --wai-fg --wai-muted --wai-accent --wai-font 跟随应用的深色配色。"
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tools::handlers::island_jobs::IslandJobs;
    use pretty_assertions::assert_eq;

    #[test]
    fn space_ids_are_slugs() {
        assert_eq!(id_base("News Board!"), "news-board");
        assert_eq!(id_base("科技新闻"), "space");
        assert_eq!(id_base("AI 周报 2026"), "ai-2026");
        for bad in ["", "../x", "a/b", "News", "-x", "a.b", "空间"] {
            assert!(!valid_space_id(bad), "{bad}");
        }
        assert!(valid_space_id("news-board-2"));
    }

    #[tokio::test]
    async fn create_list_bind_and_delete_round_trip() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let root = tmp.path().join("spaces");
        let trash = tmp.path().join("Trash");
        std::fs::create_dir_all(&trash).expect("trash");
        let jobs_path = tmp.path().join("jobs.json");
        let spaces = IslandSpaces::at(root.clone(), trash.clone(), JobStore::at(jobs_path.clone()));
        let jobs =
            IslandJobs::with_store(JobStore::at(jobs_path.clone())).with_spaces_root(root.clone());
        let caller = Caller::fixed("t-1", "main", "主会话");

        assert_eq!(
            spaces.call("space_list", &json!({}), &caller).await,
            Ok("还没有空间。用 space_create 新建一个。".to_string())
        );
        for _ in 0..2 {
            spaces
                .call(
                    "space_create",
                    &json!({"name": "News Board", "icon_svg": "<svg viewBox=\"0 0 45 45\"></svg>"}),
                    &caller,
                )
                .await
                .expect("create");
        }
        assert!(root.join("news-board/index.html").is_file());
        assert!(root.join("news-board-2/data").is_dir());
        let meta: JsonValue = serde_json::from_slice(
            &std::fs::read(root.join("news-board/space.json")).expect("read"),
        )
        .expect("json");
        assert_eq!(meta["icon"], DEFAULT_ICON);

        assert!(
            jobs.call(
                "jobs_add",
                &json!({"title": "早报", "prompt": "汇总", "schedule": {"kind": "daily", "times": ["08:00"]}, "space": "nope"}),
                &caller,
            )
            .await
            .is_err()
        );
        jobs.call(
            "jobs_add",
            &json!({"title": "早报", "prompt": "汇总", "schedule": {"kind": "daily", "times": ["08:00"]}, "space": "news-board"}),
            &caller,
        )
        .await
        .expect("add");

        let listed: JsonValue = serde_json::from_str(
            &spaces
                .call("space_list", &json!({}), &caller)
                .await
                .expect("list"),
        )
        .expect("json");
        let row = listed
            .as_array()
            .and_then(|rows| rows.iter().find(|r| r["id"] == "news-board"))
            .expect("row");
        assert_eq!(row["jobs"][0]["schedule"], "每天 08:00");

        assert!(
            spaces
                .call("space_delete", &json!({"id": "../spaces"}), &caller)
                .await
                .is_err()
        );
        spaces
            .call("space_delete", &json!({"id": "news-board"}), &caller)
            .await
            .expect("delete");
        assert!(!root.join("news-board").exists());
        assert!(trash.join("news-board/space.json").is_file());
        assert!(JobStore::at(jobs_path).load().is_empty());
    }
}
