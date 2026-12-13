//! 按 UI 框架向应用**要**无障碍树(2026-10-19,取代原 `web_content_ax` 的 WebArea 启发式)。
//!
//! 一部分框架出于性能不给外部看 AX 树,要等「有辅助技术在场」的信号才构建,信号因框架而异:
//!
//! | 框架 | 信号 | 依据 |
//! |---|---|---|
//! | Electron(含改名的 QQNT) | `AXManualAccessibility` | Electron 官方;实测 QQ 149→500 |
//! | Chromium 系浏览器、Lark | `AXEnhancedUserInterface`(有 2s 防抖) | chrome_browser_application_mac.mm |
//! | CEF | 同上;不灵时只能带 `--force-renderer-accessibility` 启动 | 实测网易云运行时两者皆无效,带参重启 198→1660 |
//! | Flutter | `AXEnhancedUserInterface`(AppKit 进程内转成私有通知) | FlutterEngine.mm |
//!
//! Qt 被查询即自激活、原生 AppKit 本就暴露,都**不发任何信号**;EUI 打到原生 app 上会让它
//! 以为 VoiceOver 在场且撤不回,所以 EUI 只发给识别出的 Chromium/CEF/Flutter。
//! 微信这类自绘 app 要了也没用,名单里记 `wake: none`,直接走视觉。
//!
//! 名单 `~/.wai/ax-wake/list.json` 由**岛**独写(内置种子 + 合并观察);内核只读,
//! 唤醒结果追加进 `observations.jsonl` 交给岛合并。名单没有的 app 当场静态扫描 bundle。

use std::collections::HashMap;
use std::io::Read;
use std::io::Write;
use std::path::Path;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::time::Duration;
use std::time::Instant;
use std::time::SystemTime;

use serde::Deserialize;
use serde::Serialize;

/// CEF 带参启动所用的 Chromium 开关。
pub(crate) const CEF_AX_SWITCH: &str = "--force-renderer-accessibility";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Framework {
    Electron,
    Chromium,
    Cef,
    Flutter,
    Unknown,
}

impl Framework {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Framework::Electron => "electron",
            Framework::Chromium => "chromium",
            Framework::Cef => "cef",
            Framework::Flutter => "flutter",
            Framework::Unknown => "unknown",
        }
    }

    fn parse(s: &str) -> Self {
        match s {
            "electron" => Framework::Electron,
            "chromium" => Framework::Chromium,
            "cef" => Framework::Cef,
            "flutter" => Framework::Flutter,
            _ => Framework::Unknown,
        }
    }
}

/// 向 app 要树的方式。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Wake {
    /// `AXManualAccessibility = true`
    Manual,
    /// `AXEnhancedUserInterface = true`
    Eui,
    /// 已知要不出来(自绘),跳过唤醒直接走视觉。
    Unavailable,
}

impl Wake {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Wake::Manual => "manual",
            Wake::Eui => "eui",
            Wake::Unavailable => "none",
        }
    }

    pub(crate) fn attr(self) -> Option<&'static str> {
        match self {
            Wake::Manual => Some("AXManualAccessibility"),
            Wake::Eui => Some("AXEnhancedUserInterface"),
            Wake::Unavailable => None,
        }
    }

    fn parse(s: &str) -> Option<Self> {
        match s {
            "manual" => Some(Wake::Manual),
            "eui" => Some(Wake::Eui),
            "none" => Some(Wake::Unavailable),
            _ => None,
        }
    }

    fn for_framework(f: Framework) -> Option<Self> {
        match f {
            Framework::Electron => Some(Wake::Manual),
            Framework::Chromium | Framework::Cef | Framework::Flutter => Some(Wake::Eui),
            Framework::Unknown => None,
        }
    }
}

/// CEF 运行时要不出树时是否带参重启(用户在卡片上的选择)。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Relaunch {
    Ask,
    Always,
    Never,
}

impl Relaunch {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Relaunch::Ask => "ask",
            Relaunch::Always => "always",
            Relaunch::Never => "never",
        }
    }
}

/// 待用户拍板的 CEF 带参重启。
#[derive(Clone, Debug)]
pub(crate) struct RelaunchAsk {
    pub(crate) pid: i32,
    pub(crate) root: PathBuf,
    pub(crate) app: String,
    pub(crate) bundle_id: Option<String>,
}

/// 一个 app 的唤醒画像:名单命中就用名单(版本对得上),否则用静态扫描。
#[derive(Clone, Debug)]
pub(crate) struct Profile {
    pub(crate) root: PathBuf,
    pub(crate) bundle_id: Option<String>,
    pub(crate) version: Option<String>,
    pub(crate) framework: Framework,
    /// None = 框架未知:只在窗口稀疏且 app 接受 Manual 时兜底试一次。
    pub(crate) wake: Option<Wake>,
    pub(crate) enabled: bool,
    pub(crate) relaunch: Relaunch,
}

// MARK: - 名单(岛独写,内核只读)

#[derive(Deserialize, Default)]
struct ListFile {
    #[serde(default)]
    apps: HashMap<String, ListEntry>,
}

#[derive(Deserialize, Clone, Default)]
struct ListEntry {
    #[serde(default)]
    framework: Option<String>,
    #[serde(default)]
    wake: Option<String>,
    #[serde(default)]
    app_version: Option<String>,
    #[serde(default)]
    policy: ListPolicy,
}

#[derive(Deserialize, Clone)]
struct ListPolicy {
    #[serde(default = "enabled_default")]
    enabled: bool,
    #[serde(default)]
    cef_relaunch: Option<String>,
}

impl Default for ListPolicy {
    fn default() -> Self {
        Self {
            enabled: true,
            cef_relaunch: None,
        }
    }
}

fn enabled_default() -> bool {
    true
}

fn list_path() -> Option<PathBuf> {
    Some(super::paths::wai_home()?.join("ax-wake").join("list.json"))
}

fn observations_path() -> Option<PathBuf> {
    Some(super::paths::wai_home()?.join("ax-wake").join("observations.jsonl"))
}

/// 名单缓存:mtime 变了才重读,最多每 2s stat 一次(岛每轮结束合并一次)。
fn list() -> Arc<ListFile> {
    struct Cache {
        checked_at: Instant,
        mtime: Option<SystemTime>,
        list: Arc<ListFile>,
    }
    static CACHE: OnceLock<Mutex<Option<Cache>>> = OnceLock::new();
    let mut guard = CACHE.get_or_init(|| Mutex::new(None)).lock().unwrap();
    if let Some(c) = guard.as_ref()
        && c.checked_at.elapsed() < Duration::from_secs(2)
    {
        return c.list.clone();
    }
    let path = list_path();
    let mtime = path
        .as_ref()
        .and_then(|p| std::fs::metadata(p).ok())
        .and_then(|m| m.modified().ok());
    if let Some(c) = guard.as_mut()
        && c.mtime == mtime
    {
        c.checked_at = Instant::now();
        return c.list.clone();
    }
    let list = Arc::new(
        path.and_then(|p| std::fs::read_to_string(p).ok())
            .and_then(|t| serde_json::from_str::<ListFile>(&t).ok())
            .unwrap_or_default(),
    );
    *guard = Some(Cache {
        checked_at: Instant::now(),
        mtime,
        list: list.clone(),
    });
    list
}

// MARK: - 静态识别

/// 按 `Contents/Frameworks` 判框架(纯函数,便于单测)。`renderer_helper` = 存在
/// `* Helper (Renderer).app`(直接在 Frameworks 下或框架的 Helpers 里);
/// `electron_marker` = 主框架二进制里有 `Electron/` 字样(仅在需要时才去扫)。
fn classify(names: &[String], renderer_helper: bool, electron_marker: impl FnOnce() -> bool) -> Framework {
    let has = |n: &str| names.iter().any(|x| x == n);
    if has("Electron Framework.framework") {
        Framework::Electron
    } else if has("Chromium Embedded Framework.framework") {
        Framework::Cef
    } else if has("FlutterMacOS.framework") {
        Framework::Flutter
    } else if renderer_helper {
        // 改了名的 Electron(QQNT.framework)与 Chromium 系浏览器/外壳(Lark)只能看二进制。
        if electron_marker() {
            Framework::Electron
        } else {
            Framework::Chromium
        }
    } else {
        Framework::Unknown
    }
}

fn detect(root: &Path) -> Framework {
    let fw_dir = root.join("Contents/Frameworks");
    let names: Vec<String> = std::fs::read_dir(&fw_dir)
        .map(|rd| {
            rd.filter_map(|e| e.ok())
                .map(|e| e.file_name().to_string_lossy().into_owned())
                .collect()
        })
        .unwrap_or_default();
    let frameworks: Vec<&String> = names.iter().filter(|n| n.ends_with(".framework")).collect();
    let renderer_helper = names.iter().any(|n| is_renderer_helper(n))
        || frameworks.iter().any(|f| {
            ["Versions/Current/Helpers", "Helpers"].iter().any(|sub| {
                std::fs::read_dir(fw_dir.join(f).join(sub))
                    .map(|rd| {
                        rd.filter_map(|e| e.ok())
                            .any(|e| is_renderer_helper(&e.file_name().to_string_lossy()))
                    })
                    .unwrap_or(false)
            })
        });
    classify(&names, renderer_helper, || {
        // 主框架 = 体积最大的那个(Chromium/Electron 内核动辄数百 MB)。
        frameworks
            .iter()
            .filter_map(|f| {
                let stem = f.trim_end_matches(".framework");
                let bin = fw_dir.join(f).join(stem);
                let len = std::fs::metadata(&bin).ok()?.len();
                Some((len, bin))
            })
            .max_by_key(|(len, _)| *len)
            .is_some_and(|(_, bin)| file_contains(&bin, b"Electron/"))
    })
}

fn is_renderer_helper(name: &str) -> bool {
    name.ends_with("Helper (Renderer).app")
}

/// 分块扫文件里是否含 `needle`(块间重叠 needle 长度,防止跨块漏判)。
fn file_contains(path: &Path, needle: &[u8]) -> bool {
    let Ok(mut f) = std::fs::File::open(path) else {
        return false;
    };
    let finder = memchr::memmem::Finder::new(needle);
    let mut buf = vec![0u8; 8 << 20];
    let mut carry = 0usize;
    loop {
        let Ok(n) = f.read(&mut buf[carry..]) else {
            return false;
        };
        if n == 0 {
            return false;
        }
        let filled = carry + n;
        if finder.find(&buf[..filled]).is_some() {
            return true;
        }
        carry = (needle.len() - 1).min(filled);
        buf.copy_within(filled - carry..filled, 0);
    }
}

/// Info.plist 里的 bundle id 与版本号。
fn bundle_info(root: &Path) -> (Option<String>, Option<String>) {
    use core_foundation::bundle::CFBundle;
    use core_foundation::string::CFString;
    use core_foundation::url::CFURL;
    let Some(bundle) = CFURL::from_path(root, true).and_then(CFBundle::new) else {
        return (None, None);
    };
    let info = bundle.info_dictionary();
    let get = |key: &str| {
        info.find(CFString::new(key))
            .and_then(|v| v.downcast::<CFString>())
            .map(|s| s.to_string())
            .filter(|s| !s.is_empty())
    };
    (
        get("CFBundleIdentifier"),
        get("CFBundleShortVersionString").or_else(|| get("CFBundleVersion")),
    )
}

/// 静态扫描结果按 (bundle 路径, 版本) 缓存:一个版本的 app 只扫一次。
fn detect_cached(root: &Path, version: Option<&str>) -> Framework {
    static CACHE: OnceLock<Mutex<HashMap<(PathBuf, Option<String>), Framework>>> = OnceLock::new();
    let key = (root.to_path_buf(), version.map(str::to_string));
    if let Some(f) = CACHE.get_or_init(Default::default).lock().unwrap().get(&key) {
        return *f;
    }
    let f = detect(root);
    CACHE.get_or_init(Default::default).lock().unwrap().insert(key, f);
    f
}

/// 本会话里卡片上选过的 CEF 重启策略(岛合并进名单前先在内存里生效)。
fn session_relaunch() -> &'static Mutex<HashMap<String, Relaunch>> {
    static M: OnceLock<Mutex<HashMap<String, Relaunch>>> = OnceLock::new();
    M.get_or_init(Default::default)
}

/// bundle 根目录 → 唤醒画像。
pub(crate) fn profile(root: &Path) -> Profile {
    let (bundle_id, version) = bundle_info(root);
    let entry = bundle_id
        .as_deref()
        .and_then(|id| list().apps.get(id).cloned())
        .unwrap_or_default();
    // 版本对不上 = app 升级过,可能换了框架:事实字段作废重扫,策略字段保留。
    let facts_valid = entry.app_version.is_none() || entry.app_version == version;
    let (framework, wake) = match (facts_valid, entry.framework.as_deref()) {
        (true, Some(f)) => {
            let f = Framework::parse(f);
            let wake = entry.wake.as_deref().and_then(Wake::parse).or_else(|| Wake::for_framework(f));
            (f, wake)
        }
        _ => {
            let f = detect_cached(root, version.as_deref());
            (f, Wake::for_framework(f))
        }
    };
    let relaunch = bundle_id
        .as_deref()
        .and_then(|id| session_relaunch().lock().unwrap().get(id).copied())
        .unwrap_or(match entry.policy.cef_relaunch.as_deref() {
            Some("always") => Relaunch::Always,
            Some("never") => Relaunch::Never,
            _ => Relaunch::Ask,
        });
    Profile {
        root: root.to_path_buf(),
        bundle_id,
        version,
        framework,
        wake,
        enabled: entry.policy.enabled,
        relaunch,
    }
}

/// 每个 pid 只要一次:要过之后树在进程生命周期内一直在,重复要只是白等。
pub(crate) fn first_attempt_for_pid(pid: i32) -> bool {
    static SEEN: OnceLock<Mutex<std::collections::HashSet<i32>>> = OnceLock::new();
    SEEN.get_or_init(Default::default).lock().unwrap().insert(pid)
}

// MARK: - 观察记录(内核只追加,岛合并)

#[derive(Serialize)]
pub(crate) struct Observation<'a> {
    pub(crate) bundle_id: &'a str,
    pub(crate) name: &'a str,
    pub(crate) app_version: Option<&'a str>,
    pub(crate) framework: &'a str,
    pub(crate) wake: &'a str,
    /// "ok" / "failed"
    pub(crate) verified: &'a str,
    pub(crate) before: usize,
    pub(crate) after: usize,
}

pub(crate) fn record(obs: &Observation<'_>) {
    let mut line = serde_json::to_value(obs).unwrap_or_default();
    line["kind"] = "wake".into();
    append(line);
}

/// 卡片选择:本会话立即生效,同时追加给岛合并进策略字段。
pub(crate) fn remember_relaunch(bundle_id: &str, choice: Relaunch) {
    session_relaunch()
        .lock()
        .unwrap()
        .insert(bundle_id.to_string(), choice);
    append(serde_json::json!({
        "kind": "policy",
        "bundle_id": bundle_id,
        "cef_relaunch": choice.as_str(),
    }));
}

fn append(mut line: serde_json::Value) {
    let Some(path) = observations_path() else {
        return;
    };
    line["at"] = chrono::Utc::now()
        .to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
        .into();
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(&path) {
        let _ = writeln!(f, "{line}");
    }
}

#[cfg(test)]
mod tests {
    use super::Framework;
    use super::Wake;
    use super::classify;
    use super::file_contains;

    fn names(v: &[&str]) -> Vec<String> {
        v.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn frameworks_are_classified_by_bundle_layout() {
        let never = || panic!("不该扫二进制");
        assert_eq!(classify(&names(&["Electron Framework.framework"]), true, never), Framework::Electron);
        assert_eq!(classify(&names(&["Chromium Embedded Framework.framework"]), true, never), Framework::Cef);
        assert_eq!(classify(&names(&["FlutterMacOS.framework"]), false, never), Framework::Flutter);
        // 改名的 Electron(QQNT)与 Chromium 外壳(Lark)只能靠二进制里的 Electron/ 区分。
        assert_eq!(classify(&names(&["QQNT.framework"]), true, || true), Framework::Electron);
        assert_eq!(classify(&names(&["Lark Framework.framework"]), true, || false), Framework::Chromium);
        // Qt / 原生:没有渲染进程,不扫二进制。
        assert_eq!(classify(&names(&["QtCore.framework"]), false, never), Framework::Unknown);
    }

    #[test]
    fn eui_only_goes_to_chromium_cef_flutter() {
        assert_eq!(Wake::for_framework(Framework::Electron), Some(Wake::Manual));
        assert_eq!(Wake::for_framework(Framework::Chromium), Some(Wake::Eui));
        assert_eq!(Wake::for_framework(Framework::Cef), Some(Wake::Eui));
        assert_eq!(Wake::for_framework(Framework::Flutter), Some(Wake::Eui));
        assert_eq!(Wake::for_framework(Framework::Unknown), None);
    }

    #[test]
    fn needle_across_chunk_boundary_is_found() {
        let dir = std::env::temp_dir().join(format!("ax-wake-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("bin");
        // 让 "Electron/" 横跨第一个 8MB 块的边界。
        let mut data = vec![0u8; (8 << 20) - 4];
        data.extend_from_slice(b"Electron/37.1.0");
        std::fs::write(&path, &data).unwrap();
        assert!(file_contains(&path, b"Electron/"));
        assert!(!file_contains(&path, b"Chromium Embedded"));
        let _ = std::fs::remove_dir_all(dir);
    }
}
