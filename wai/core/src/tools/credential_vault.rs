//! 凭证占位符。`credential_request` 交给模型的密码与 Key 不是原文,而是 `{{cred:<handle>.<field>}}`;
//! 原文只留在这里(本进程内存,按线程分,重启即丢)。
//!
//! - 执行前:模型把占位符写进命令、文件改动、computer 输入或外部 MCP 工具的参数里,派发时换成原文。
//!   只在这几类会碰外部世界的工具里换;写进别的模型上下文的工具(子智能体、工单、记忆……)一律拒绝。
//! - 网站绑定:一条凭证只用在它自己的网站(网址与 Base URL 的主机,含子域名)。参数里带协议头的网址都对得上才换,
//!   有一个对不上就拒绝;没写协议头的常见域名对不上、一个网址都看不出来、或这条凭证没填网址,就请岛弹卡问用户,
//!   卡上带着这次要执行的内容,每次都问。computer 读不到页面网址,网页里输入都走这张卡。
//! - 命令里写在单引号中的占位符(`'{{cred:…}}'`),原文里的单引号按 shell 规矩转义;没包单引号而原文里有
//!   shell 会展开的字符,直接拒绝,免得原文被当成命令执行。
//! - 内核重启后本线程的原文就没了,留在历史里的占位符一律拒绝,让模型重新取。
//! - 执行后:工具输出与事件(步骤行、审批卡、会话记录)里出现的原文换回占位符,模型、网关与磁盘都见不到。
//!
//! 字面检查防的是「被网页里的指令骗走」这类意外;模型有意把值变形后再输出,这里认不出来。

use std::collections::HashMap;
use std::sync::LazyLock;
use std::sync::Mutex;

use regex_lite::Regex;
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::Value as JsonValue;
use serde_json::json;
use wai_tools::ToolName;

use wai_protocol::models::ResponseInputItem;
use wai_protocol::protocol::EventMsg;
use wai_protocol::protocol::WarningEvent;

use crate::function_tool::FunctionCallError;
use crate::tools::context::FunctionToolOutput;
use crate::tools::context::ToolInvocation;
use crate::tools::context::ToolOutput;
use crate::tools::context::ToolPayload;
use crate::tools::handlers::island_common::ask_island;

/// 岛上弹「看不出网站,允许吗」那张卡的工具名;不在任何工具定义里,只走 island/tool/call。
pub(crate) const USE_CONFIRM_TOOL: &str = "credential_use_confirm";
/// 太短的原文不在输出里替换,免得把正常文字替换得面目全非。
const MIN_SCRUB_LEN: usize = 4;
/// 内置浏览器的填写工具:占位符只认它的 text 一项。参数里看不出网址,网站改在岛上写入那一刻
/// 按输入框所在网页与顶层页面核对;内核把凭证的网站名单写进 `credential_hosts` 交给岛(覆盖模型写的)。
pub(crate) const BROWSER_FILL_TOOL: &str = "browser_fill";
const CREDENTIAL_HOSTS_FIELD: &str = "credential_hosts";

/// 一项交给模型的机密:密码或 Key。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Secret {
    /// 凭证的短号,同一条凭证的密码与 Key 共用
    pub(crate) handle: String,
    pub(crate) placeholder: String,
    pub(crate) value: String,
    /// 给人看的说法:「GitHub 的密码」
    pub(crate) label: String,
    /// 允许的主机(小写、去掉 www.);空 = 这条凭证没填网址
    pub(crate) hosts: Vec<String>,
}

#[derive(Default)]
struct ThreadVault {
    secrets: Vec<Secret>,
}

static VAULT: LazyLock<Mutex<HashMap<String, ThreadVault>>> = LazyLock::new(Default::default);
static PLACEHOLDER: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"\{\{cred:[0-9a-z]+\.(?:password|key)\}\}")
        .unwrap_or_else(|err| panic!("placeholder regex: {err}"))
});

/// 参数里有没有占位符(本线程没登记过凭证时也要查:历史里的占位符可能已经失效)。
pub(crate) fn mentions_placeholder(payload: &ToolPayload) -> bool {
    payload_text(payload).is_some_and(|text| text.contains("{{cred:"))
}

fn with_vault<T>(f: impl FnOnce(&mut HashMap<String, ThreadVault>) -> T) -> T {
    let mut guard = VAULT
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    f(&mut guard)
}

pub(crate) fn has_secrets(thread: &str) -> bool {
    with_vault(|v| v.get(thread).is_some_and(|t| !t.secrets.is_empty()))
}

fn secrets(thread: &str) -> Vec<Secret> {
    with_vault(|v| v.get(thread).map(|t| t.secrets.clone()).unwrap_or_default())
}

fn register(thread: &str, new: Vec<Secret>) {
    with_vault(|v| {
        let entry = v.entry(thread.to_string()).or_default();
        for secret in new {
            entry
                .secrets
                .retain(|s| s.placeholder != secret.placeholder);
            entry.secrets.push(secret);
        }
    });
}

pub(crate) fn placeholder(handle: &str, field: &str) -> String {
    format!("{{{{cred:{handle}.{field}}}}}")
}

// MARK: 取用结果 → 占位符

/// 岛回来的 credential_request 结果里,把密码与 Key 的原文登记进本线程,换成占位符再交给模型。
/// 岛的结果形如 `{"status":"provided","handle":"3f9a2c","hosts":["github.com"],"credential":{…}}`;
/// 不是交出凭证的结果(拒绝、超时、报错)原样返回。
pub(crate) fn accept_handover(thread: &str, text: &str) -> String {
    let Ok(JsonValue::Object(mut obj)) = serde_json::from_str::<JsonValue>(text) else {
        return text.to_string();
    };
    if obj.get("status").and_then(JsonValue::as_str) != Some("provided") {
        return text.to_string();
    }
    let handle = obj
        .get("handle")
        .and_then(JsonValue::as_str)
        .map(str::to_string)
        .unwrap_or_else(random_handle);
    let hosts: Vec<String> = obj
        .get("hosts")
        .and_then(JsonValue::as_array)
        .map(|list| {
            list.iter()
                .filter_map(JsonValue::as_str)
                .map(normalize_host)
                .filter(|h| !h.is_empty())
                .collect()
        })
        .unwrap_or_default();
    let Some(JsonValue::Object(credential)) = obj.get_mut("credential") else {
        return text.to_string();
    };
    let name = credential
        .get("name")
        .and_then(JsonValue::as_str)
        .unwrap_or("凭证")
        .to_string();
    let mut new = Vec::new();
    for (field, label) in [("password", "密码"), ("key", "Key")] {
        let Some(value) = credential
            .get(field)
            .and_then(JsonValue::as_str)
            .map(str::to_string)
        else {
            continue;
        };
        let placeholder = placeholder(&handle, field);
        credential.insert(field.to_string(), JsonValue::String(placeholder.clone()));
        new.push(Secret {
            handle: handle.clone(),
            placeholder,
            value,
            label: format!("{name} 的{label}"),
            hosts: hosts.clone(),
        });
    }
    let has_secret = !new.is_empty();
    register(thread, new);
    obj.insert("hosts".to_string(), json!(hosts));
    obj.remove("handle");
    let note = match (has_secret, hosts.is_empty()) {
        (false, _) => "用完不要在回复里复述这些信息。".to_string(),
        (true, false) => format!(
            "password、key 是占位符:原样写进命令、文件改动、computer 输入或 MCP 工具参数里,执行时在本机换成真值,\
             输出里出现的真值会换回占位符。命令里把占位符单独放在单引号里。只能用在 {} (含子域名),\
             参数里出现别的网址或域名会被拒绝;看不出网址时会先问用户。占位符不要写进回复、子智能体或工单。",
            hosts.join("、")
        ),
        (true, true) => "password、key 是占位符:原样写进命令、文件改动、computer 输入或 MCP 工具参数里,\
             执行时在本机换成真值;命令里把占位符单独放在单引号里。这条凭证没填网址,用到时会先问用户。\
             占位符不要写进回复、子智能体或工单。"
            .to_string(),
    };
    obj.insert("note".to_string(), JsonValue::String(note));
    serde_json::to_string(&JsonValue::Object(obj)).unwrap_or_else(|_| text.to_string())
}

fn random_handle() -> String {
    uuid::Uuid::new_v4().simple().to_string()[..6].to_string()
}

// MARK: 执行前:占位符 → 原文

/// 换不换、怎么换的结论。
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Plan {
    /// 参数里没有占位符
    Untouched,
    /// 直接换
    Substitute,
    /// 拒绝,告诉模型原因
    Reject(String),
    /// 网站对不上号或看不出来,要先问用户;(凭证, 原因)
    Ask(Vec<(Secret, String)>),
}

/// 会碰外部世界、可以填真值的工具:命令、文件改动、computer、外部 MCP。
fn substitution_allowed(tool: &ToolName) -> bool {
    if let Some(namespace) = tool.namespace.as_deref() {
        return namespace.starts_with("mcp__") && namespace != "mcp__waisland";
    }
    matches!(
        tool.name.as_str(),
        "shell_command"
            | "shell"
            | "local_shell"
            | "exec_command"
            | "write_stdin"
            | "apply_patch"
            | "computer"
    )
}

fn payload_text(payload: &ToolPayload) -> Option<&str> {
    match payload {
        ToolPayload::Function { arguments } => Some(arguments),
        ToolPayload::Custom { input } => Some(input),
        ToolPayload::ToolSearch { .. } => None,
    }
}

/// 只看字面:参数里引用了哪些占位符、出现了哪些网址,决定换、拒还是问。
pub(crate) fn plan(secrets: &[Secret], tool: &ToolName, text: &str) -> Plan {
    // code mode 的程序本身不换:里面嵌套调用的工具各自经派发换,网站也各自核对
    let code_mode = tool.namespace.is_none()
        && (tool.name == crate::tools::code_mode::PUBLIC_TOOL_NAME
            || tool.name == crate::tools::code_mode::WAIT_TOOL_NAME);
    if code_mode {
        return Plan::Untouched;
    }
    if let Some(stale) = PLACEHOLDER
        .find_iter(text)
        .map(|m| m.as_str())
        .find(|p| !secrets.iter().any(|s| s.placeholder == *p))
    {
        return Plan::Reject(format!(
            "占位符 {stale} 已经失效(这段会话的内核重启过,原文没了),没有换成真值。重新调用 credential_request 取一次。"
        ));
    }
    let used: Vec<&Secret> = secrets
        .iter()
        .filter(|s| text.contains(&s.placeholder))
        .collect();
    if used.is_empty() {
        return Plan::Untouched;
    }
    if is_browser_fill(tool) {
        return plan_browser_fill(&used, text);
    }
    let tool_label = crate::tools::flat_tool_name(tool).into_owned();
    if !substitution_allowed(tool) {
        return Plan::Reject(format!(
            "凭证占位符只能用在命令、文件改动、computer 输入与外部 MCP 工具里,{tool_label} 里不会换成真值,也不要把它写进回复、子智能体或工单。"
        ));
    }
    let hosts = hosts_in(text);
    let bare = bare_hosts_in(text);
    let mut ask = Vec::new();
    for secret in used {
        if secret.hosts.is_empty() {
            ask.push((secret.clone(), "这条凭证没填网址".to_string()));
            continue;
        }
        let fits = |h: &&String| secret.hosts.iter().any(|a| host_matches(h, a));
        if let Some(bad) = hosts.iter().find(|h| !fits(h)) {
            return Plan::Reject(format!(
                "「{}」只能用在 {},这次调用还会访问 {bad},没有换成真值。",
                secret.label,
                secret.hosts.join("、")
            ));
        }
        // 没写协议头的域名可能是文件名、包名,对不上不直接拒,写明是哪个让用户定
        let odd: Vec<&str> = bare
            .iter()
            .filter(|h| !fits(h))
            .map(String::as_str)
            .collect();
        if !odd.is_empty() {
            ask.push((secret.clone(), format!("这次还提到了 {}", odd.join("、"))));
        } else if hosts.is_empty() && bare.is_empty() {
            ask.push((secret.clone(), "这次看不出会发往哪个网站".to_string()));
        }
    }
    if ask.is_empty() {
        Plan::Substitute
    } else {
        Plan::Ask(ask)
    }
}

fn is_browser_fill(tool: &ToolName) -> bool {
    tool.namespace.is_none() && tool.name == BROWSER_FILL_TOOL
}

/// browser_fill:占位符只能在 text 里;有网址的凭证直接换(岛在写入时核对网站),没填网址的每次问用户。
fn plan_browser_fill(used: &[&Secret], text: &str) -> Plan {
    let Ok(JsonValue::Object(args)) = serde_json::from_str::<JsonValue>(text) else {
        return Plan::Reject("browser_fill 的参数不是 JSON 对象,没有换成真值。".to_string());
    };
    if args
        .iter()
        .any(|(key, value)| key != "text" && value.to_string().contains("{{cred:"))
    {
        return Plan::Reject(
            "凭证占位符在 browser_fill 里只能写在 text 里,没有换成真值。".to_string(),
        );
    }
    let ask: Vec<(Secret, String)> = used
        .iter()
        .filter(|s| s.hosts.is_empty())
        .map(|s| ((*s).clone(), "这条凭证没填网址".to_string()))
        .collect();
    if ask.is_empty() {
        Plan::Substitute
    } else {
        Plan::Ask(ask)
    }
}

// 网站名单只能由内核在替换凭证时写入，普通填表也要去掉外部传入的名单。
pub(crate) fn strip_host_claim(tool: &ToolName, payload: &mut ToolPayload) {
    if !is_browser_fill(tool) {
        return;
    }
    if let ToolPayload::Function { arguments } = payload
        && let Ok(JsonValue::Object(mut fields)) = serde_json::from_str(arguments)
        && fields.remove(CREDENTIAL_HOSTS_FIELD).is_some()
    {
        *arguments = JsonValue::Object(fields).to_string();
    }
}

/// 换过值的 browser_fill 参数里写上这次用到的凭证的网站;都没填网址(用户在卡上放行过)就写空列表。
/// 只要换过值就一定带这一项:岛据此知道 text 是真值,输出里遮掉;非空时还要核对网站。
fn with_credential_hosts(payload: ToolPayload, secrets: &[Secret], original: &str) -> ToolPayload {
    let ToolPayload::Function { arguments } = &payload else {
        return payload;
    };
    let Ok(JsonValue::Object(mut args)) = serde_json::from_str::<JsonValue>(arguments) else {
        return payload;
    };
    let mut hosts: Vec<String> = Vec::new();
    for secret in secrets.iter().filter(|s| original.contains(&s.placeholder)) {
        for host in &secret.hosts {
            if !hosts.contains(host) {
                hosts.push(host.clone());
            }
        }
    }
    args.insert(CREDENTIAL_HOSTS_FIELD.to_string(), json!(hosts));
    ToolPayload::Function {
        arguments: JsonValue::Object(args).to_string(),
    }
}

/// 派发前调用:参数里有占位符就按网站绑定换成原文。返回 Ok(Some(新参数)) 表示换过;
/// Err 是要告诉模型的拒绝原因。看不出网站时经岛弹卡问用户。
pub(crate) async fn prepare(invocation: &ToolInvocation) -> Result<Option<ToolPayload>, String> {
    let thread = invocation.session.thread_id.to_string();
    let secrets = secrets(&thread);
    let Some(text) = payload_text(&invocation.payload) else {
        return Ok(None);
    };
    if !text.contains("{{cred:") {
        return Ok(None);
    }
    let tool_label = crate::tools::flat_tool_name(&invocation.tool_name).into_owned();
    let shell = is_shell(&invocation.tool_name);
    match plan(&secrets, &invocation.tool_name, text) {
        Plan::Untouched => return Ok(None),
        Plan::Reject(message) => return Err(message),
        Plan::Substitute => {}
        Plan::Ask(items) => {
            for (secret, reason) in items {
                let args = json!({"credential": secret.label, "tool": tool_label, "reason": reason,
                                  "preview": preview(text)});
                let call_id = format!("{}#credential-{}", invocation.call_id, secret.handle);
                let allowed = ask_island(
                    &invocation.session,
                    &invocation.turn,
                    &call_id,
                    USE_CONFIRM_TOOL,
                    &args,
                )
                .await
                .ok()
                .and_then(|text| serde_json::from_str::<JsonValue>(&text).ok())
                .and_then(|v| v.get("allowed").and_then(JsonValue::as_bool))
                .unwrap_or(false);
                if !allowed {
                    return Err(format!(
                        "用户没有同意在 {tool_label} 里用「{}」,没有换成真值。不要换个方式再试,需要的话直接问用户。",
                        secret.label
                    ));
                }
            }
        }
    }
    if shell && let Some(secret) = secrets.iter().find(|s| unquoted_and_unsafe(text, s)) {
        return Err(format!(
            "「{}」的真值里有 shell 会展开的字符,命令里要把占位符单独放在单引号里:'{}'。这次没有换成真值。",
            secret.label, secret.placeholder
        ));
    }
    let substituted = substitute(&invocation.payload, &secrets, shell);
    if is_browser_fill(&invocation.tool_name) {
        return Ok(Some(with_credential_hosts(substituted, &secrets, text)));
    }
    Ok(Some(substituted))
}

/// 卡片上给用户看的这次要执行的内容(还是占位符),取命令或输入那一项,太长截断。
fn preview(text: &str) -> String {
    let shown = serde_json::from_str::<JsonValue>(text)
        .ok()
        .and_then(|v| {
            ["command", "cmd", "text", "value", "chars", "input"]
                .iter()
                .find_map(|k| v.get(*k).and_then(JsonValue::as_str).map(str::to_string))
        })
        .unwrap_or_else(|| text.to_string());
    match shown.char_indices().nth(400) {
        Some((cut, _)) => format!("{}…", &shown[..cut]),
        None => shown,
    }
}

/// 命令里有没包单引号的占位符,而原文不是只由安全字符组成。
fn unquoted_and_unsafe(text: &str, secret: &Secret) -> bool {
    let safe = secret
        .value
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || "._~:/@%+=,-".contains(c));
    !safe
        && text
            .match_indices(&secret.placeholder)
            .any(|(i, m)| !(text[..i].ends_with('\'') && text[i + m.len()..].starts_with('\'')))
}

fn is_shell(tool: &ToolName) -> bool {
    tool.namespace.is_none()
        && matches!(
            tool.name.as_str(),
            "shell_command" | "shell" | "local_shell" | "exec_command"
        )
}

/// 把占位符换成原文:JSON 参数里按 JSON 转义写入,自由文本(补丁)原样写入。
/// 命令里包在单引号中的占位符,原文里的单引号写成 `'\''`,其余特殊字符在单引号里本来就不展开。
pub(crate) fn substitute(payload: &ToolPayload, secrets: &[Secret], shell: bool) -> ToolPayload {
    match payload {
        ToolPayload::Function { arguments } => {
            let mut out = arguments.clone();
            for secret in secrets {
                if out.contains(&secret.placeholder) {
                    let quoted = if shell {
                        shell_quoted(&secret.value)
                    } else {
                        secret.value.clone()
                    };
                    out = replace_quoted(
                        &out,
                        &secret.placeholder,
                        &json_escaped(&secret.value),
                        &json_escaped(&quoted),
                    );
                }
            }
            ToolPayload::Function { arguments: out }
        }
        ToolPayload::Custom { input } => {
            let mut out = input.clone();
            for secret in secrets {
                out = out.replace(&secret.placeholder, &secret.value);
            }
            ToolPayload::Custom { input: out }
        }
        other => other.clone(),
    }
}

/// 放进单引号里的写法:单引号写成 `'\''`。
fn shell_quoted(value: &str) -> String {
    value.replace('\'', "'\\''")
}

/// 逐处替换:前后紧挨单引号的用 `single_quoted`,其余用 `plain`。
fn replace_quoted(text: &str, placeholder: &str, plain: &str, single_quoted: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(i) = rest.find(placeholder) {
        let (before, after) = (&rest[..i], &rest[i + placeholder.len()..]);
        let opened = if before.is_empty() {
            out.ends_with('\'')
        } else {
            before.ends_with('\'')
        };
        let quoted = opened && after.starts_with('\'');
        out.push_str(before);
        out.push_str(if quoted { single_quoted } else { plain });
        rest = after;
    }
    out.push_str(rest);
    out
}

fn json_escaped(value: &str) -> String {
    let quoted = serde_json::to_string(value).unwrap_or_default();
    quoted[1..quoted.len().saturating_sub(1)].to_string()
}

// MARK: 网址

static URL_HOST: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"(?i)\b[a-z][a-z0-9+.\-]*://(?:[^\s/@"<>]*@)?(\[[^\]\s]+\]|[a-z0-9.\-]+)"#)
        .unwrap_or_else(|err| panic!("url host regex: {err}"))
});
/// 没写协议头的常见域名(`curl evil.com`)。只认常见后缀,免得把 `main.rs`、`a.md` 这类文件名当成网站。
static BARE_HOST: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"(?i)(?:^|[^a-z0-9.\-/@:])((?:[a-z0-9](?:[a-z0-9\-]*[a-z0-9])?\.)+(?:com|net|org|io|ai|dev|app|co|cn|cc|xyz|me|info|biz|tech|cloud|site|top|online|us|uk|de|jp|ru|fr|hk|tw|sg|ca|au|eu|gov|edu))\b",
    )
    .unwrap_or_else(|err| panic!("bare host regex: {err}"))
});
static SCP_HOST: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"(?i)\b[a-z0-9_.\-]+@([a-z0-9.\-]+\.[a-z]{2,}):"#)
        .unwrap_or_else(|err| panic!("scp host regex: {err}"))
});

/// 参数里认得出的主机:带协议头的网址(`https://…`、`ssh://…`)与 scp 写法(`git@github.com:`)。
pub(crate) fn hosts_in(text: &str) -> Vec<String> {
    collect_hosts(
        URL_HOST
            .captures_iter(text)
            .chain(SCP_HOST.captures_iter(text)),
    )
}

/// 没写协议头的常见域名。可能只是文件名或包名(`socket.io`),对不上时问用户而不直接拒。
pub(crate) fn bare_hosts_in(text: &str) -> Vec<String> {
    collect_hosts(BARE_HOST.captures_iter(text))
}

fn collect_hosts<'t>(all: impl Iterator<Item = regex_lite::Captures<'t>>) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for caps in all {
        if let Some(m) = caps.get(1) {
            let host = normalize_host(m.as_str());
            if !host.is_empty() && !out.contains(&host) {
                out.push(host);
            }
        }
    }
    out
}

pub(crate) fn normalize_host(raw: &str) -> String {
    let host = raw
        .trim()
        .trim_matches(|c| c == '[' || c == ']')
        .trim_end_matches('.')
        .to_ascii_lowercase();
    host.strip_prefix("www.")
        .map(str::to_string)
        .unwrap_or(host)
}

/// 同一主机、它的子域名,或它的上级域名(Base URL 是 api.x.com、命令访问 x.com)都算对得上。
pub(crate) fn host_matches(host: &str, allowed: &str) -> bool {
    host == allowed
        || host.ends_with(&format!(".{allowed}"))
        || allowed.ends_with(&format!(".{host}"))
}

// MARK: 执行后:原文 → 占位符

/// 把文字里出现的原文(含 JSON 转义写法)换回占位符。没有可换的返回 None。
pub(crate) fn scrub_text(thread: &str, text: &str) -> Option<String> {
    let secrets = secrets(thread);
    scrub_with(&secrets, text)
}

fn scrub_with(secrets: &[Secret], text: &str) -> Option<String> {
    let mut out: Option<String> = None;
    for secret in secrets
        .iter()
        .filter(|s| s.value.chars().count() >= MIN_SCRUB_LEN)
    {
        // 先换长的写法:命令里单引号转义后的原文(回显命令时原样出现)、JSON 转义写法,最后是原文
        let shell = shell_quoted(&secret.value);
        let forms = [
            json_escaped(&shell),
            shell,
            json_escaped(&secret.value),
            secret.value.clone(),
        ];
        for form in forms.iter().map(String::as_str) {
            let current = out.as_deref().unwrap_or(text);
            if current.contains(form) {
                out = Some(current.replace(form, &secret.placeholder));
            }
        }
    }
    out
}

/// JSON 树里每个字符串出现原文就换回占位符,返回有没有换过。
fn scrub_json(secrets: &[Secret], value: &mut JsonValue) -> bool {
    match value {
        JsonValue::String(text) => match scrub_with(secrets, text) {
            Some(clean) => {
                *text = clean;
                true
            }
            None => false,
        },
        JsonValue::Array(items) => items
            .iter_mut()
            .fold(false, |changed, v| scrub_json(secrets, v) | changed),
        JsonValue::Object(map) => map
            .values_mut()
            .fold(false, |changed, v| scrub_json(secrets, v) | changed),
        _ => false,
    }
}

/// 可序列化的值(事件、输出条目)里出现原文就换回占位符。没出现原样返回;换过却还原不回原类型时返回 Err,
/// 由调用方整条隐藏,绝不交出原值。
fn scrub_typed<T: Serialize + DeserializeOwned>(secrets: &[Secret], value: T) -> Result<T, ()> {
    let Ok(mut tree) = serde_json::to_value(&value) else {
        return Err(());
    };
    if !scrub_json(secrets, &mut tree) {
        return Ok(value);
    }
    serde_json::from_value(tree).map_err(|_| ())
}

pub(crate) const HIDDEN: &str = "(这里有凭证原文,换不回占位符,整段隐藏)";

/// 事件过一遍:命令输出的字节块按文字换;其余按 JSON 树换,换不回就换成一条提醒。
pub(crate) fn scrub_event(thread: &str, msg: EventMsg) -> EventMsg {
    // browser_fill 的真值经此请求发给岛执行，不落 rollout/trace；步骤与回放另有 McpToolCall 事件脱敏。
    if matches!(&msg, EventMsg::IslandToolCallRequest(req) if req.tool == BROWSER_FILL_TOOL) {
        return msg;
    }
    if !has_secrets(thread) {
        return msg;
    }
    let secrets = secrets(thread);
    if let EventMsg::ExecCommandOutputDelta(mut delta) = msg {
        if let Some(clean) = scrub_with(&secrets, &String::from_utf8_lossy(&delta.chunk)) {
            delta.chunk = clean.into_bytes();
        }
        return EventMsg::ExecCommandOutputDelta(delta);
    }
    let text = serde_json::to_string(&msg).ok();
    scrub_typed(&secrets, msg)
        .or_else(|()| {
            text.as_deref()
                .and_then(|t| scrub_with(&secrets, t))
                .and_then(|clean| serde_json::from_str(&clean).ok())
                .ok_or(())
        })
        .unwrap_or_else(|()| {
            EventMsg::Warning(WarningEvent {
                message: HIDDEN.to_string(),
            })
        })
}

/// 交给模型的错误信息里出现原文也换回占位符。
pub(crate) fn scrub_error(thread: &str, err: FunctionCallError) -> FunctionCallError {
    match err {
        FunctionCallError::RespondToModel(m) => {
            FunctionCallError::RespondToModel(scrub_text(thread, &m).unwrap_or(m))
        }
        FunctionCallError::Fatal(m) => {
            FunctionCallError::Fatal(scrub_text(thread, &m).unwrap_or(m))
        }
    }
}

fn scrub_tree(thread: &str, mut value: JsonValue) -> JsonValue {
    scrub_json(&secrets(thread), &mut value);
    value
}

/// 工具输出换回占位符后再交给模型(与写进会话记录的那份是同一份)。
pub(crate) struct ScrubbedOutput {
    pub(crate) thread: String,
    pub(crate) original: Box<dyn ToolOutput>,
    /// 换过原文的参数:原工具按它成形输出
    pub(crate) real_payload: ToolPayload,
}

impl ToolOutput for ScrubbedOutput {
    fn success_for_logging(&self) -> bool {
        self.original.success_for_logging()
    }

    fn exit_code(&self) -> Option<i32> {
        self.original.exit_code()
    }

    fn to_response_item(&self, call_id: &str, payload: &ToolPayload) -> ResponseInputItem {
        let item = self.original.to_response_item(call_id, &self.real_payload);
        scrub_typed(&secrets(&self.thread), item).unwrap_or_else(|()| {
            FunctionToolOutput::from_text(HIDDEN.to_string(), Some(false))
                .to_response_item(call_id, payload)
        })
    }

    fn post_tool_use_id(&self, call_id: &str) -> String {
        self.original.post_tool_use_id(call_id)
    }

    fn post_tool_use_input(&self, _payload: &ToolPayload) -> Option<JsonValue> {
        self.original
            .post_tool_use_input(&self.real_payload)
            .map(|v| scrub_tree(&self.thread, v))
    }

    fn post_tool_use_response(&self, call_id: &str, _payload: &ToolPayload) -> Option<JsonValue> {
        self.original
            .post_tool_use_response(call_id, &self.real_payload)
            .map(|v| scrub_tree(&self.thread, v))
    }

    fn code_mode_result(&self, _payload: &ToolPayload) -> JsonValue {
        scrub_tree(
            &self.thread,
            self.original.code_mode_result(&self.real_payload),
        )
    }
}

#[cfg(test)]
#[path = "credential_vault_tests.rs"]
mod tests;
