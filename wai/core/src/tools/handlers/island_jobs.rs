//! 定时任务:jobs_add、jobs_list、jobs_update、jobs_remove。
//! 读写 `~/.wai/jobs/jobs.json`,格式与岛上的 `JobStore` 一致(岛的调度器每次到点都重新读这份文件)。
//! 校验规则与岛上的 `JobSchedule.swift` 一致,两侧的测试跑同一份用例 `island_specs/jobs_cases.json`;改规则先改用例。
//! `jobs_run` 要让主会话起一轮,留在岛上做。

use std::collections::BTreeMap;
use std::collections::BTreeSet;
use std::path::PathBuf;

use chrono::DateTime;
use chrono::Datelike;
use chrono::Duration;
use chrono::Local;
use chrono::NaiveDate;
use chrono::NaiveDateTime;
use chrono::NaiveTime;
use chrono::TimeZone;
use chrono::Timelike;
use chrono::Utc;
use serde::Deserialize;
use serde::Deserializer;
use serde::Serialize;
use serde::Serializer;
use serde_json::Value as JsonValue;
use serde_json::json;

use super::island_common::Args;
use super::island_common::Caller;
use super::island_common::IslandGroup;
use super::island_common::IslandResult;
use super::island_common::wai_home;
use super::island_spaces;
use super::island_policy::Role;

/// 间隔上限:一年。
const MAX_INTERVAL_MINUTES: i64 = 525_600;

/// 内置「主动检查」:用户删不掉只能关。
const PROACTIVE_CHECK_ID: &str = "proactive-check";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct JobActiveHours {
    pub(crate) start: String,
    pub(crate) end: String,
}

impl JobActiveHours {
    /// 起止的分钟数;格式不对为 None。
    fn bounds(&self) -> Option<(u32, u32)> {
        let (sh, sm) = parse_clock(&self.start)?;
        let (eh, em) = parse_clock(&self.end)?;
        Some((sh * 60 + sm, eh * 60 + em))
    }

    fn contains(&self, minute: u32) -> bool {
        match self.bounds() {
            None => true,
            Some((s, e)) if s < e => minute >= s && minute < e,
            Some((s, e)) => minute >= s || minute < e,
        }
    }

    fn validate(&self) -> Result<(), String> {
        for (name, text) in [("start", &self.start), ("end", &self.end)] {
            if parse_clock(text).is_none() {
                return Err(format!("active_hours.{name} 格式必须为 HH:MM: {text}"));
            }
        }
        if self.bounds().is_some_and(|(s, e)| s == e) {
            return Err("active_hours 开始与结束不能相同。".to_string());
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
/// 例外与边界。对所有会自动触发的节奏一视同仁,写了就生效。
pub(crate) struct JobConstraints {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(crate) exclude_dates: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(crate) exclude_weekdays: Vec<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) active_hours: Option<JobActiveHours>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) start_date: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) end_date: Option<String>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub(crate) ignore_quiet_hours: bool,
}

fn is_false(b: &bool) -> bool {
    !*b
}

impl JobConstraints {
    pub(crate) fn is_empty(&self) -> bool {
        *self == Self::default()
    }

    /// 查格式,星期去重排序;不增不减任何条件。
    fn validated(mut self) -> Result<Self, String> {
        for token in &self.exclude_dates {
            if !validate_exclude_date_token(token) {
                return Err(format!(
                    "exclude_dates 格式错误「{token}」,应为 YYYY-MM-DD 或 YYYY-MM-DD..YYYY-MM-DD。"
                ));
            }
        }
        let weekdays: BTreeSet<u32> = self.exclude_weekdays.iter().copied().collect();
        if let Some(bad) = weekdays.iter().find(|w| !(1..=7).contains(*w)) {
            return Err(format!("exclude_weekdays 必须在 1..7 之间: {bad}"));
        }
        if weekdays.len() == 7 {
            return Err("exclude_weekdays 不能把一周七天全排除。".to_string());
        }
        self.exclude_weekdays = weekdays.into_iter().collect();
        for (name, value) in [
            ("start_date", &self.start_date),
            ("end_date", &self.end_date),
        ] {
            if let Some(text) = value
                && parse_ymd(text).is_none()
            {
                return Err(format!(
                    "{name} 格式错误: {text},应为 YYYY-MM-DD,年份 1970 到 2100。"
                ));
            }
        }
        if let (Some(sd), Some(ed)) = (&self.start_date, &self.end_date)
            && sd > ed
        {
            return Err("end_date 不能早于 start_date。".to_string());
        }
        if let Some(hours) = &self.active_hours {
            hours.validate()?;
        }
        Ok(self)
    }

    fn allows_date(&self, day: NaiveDate) -> bool {
        let s = day.format("%Y-%m-%d").to_string();
        if self.start_date.as_ref().is_some_and(|sd| s < *sd)
            || self.end_date.as_ref().is_some_and(|ed| s > *ed)
            || self
                .exclude_weekdays
                .contains(&day.weekday().number_from_monday())
        {
            return false;
        }
        !self
            .exclude_dates
            .iter()
            .any(|token| match parse_date_range(token) {
                Some((a, b)) => s.as_str() >= a && s.as_str() <= b,
                None => s == *token,
            })
    }

    fn allows_minute(&self, minute: u32) -> bool {
        self.active_hours
            .as_ref()
            .is_none_or(|h| h.contains(minute))
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub(crate) enum JobSchedule {
    Manual,
    #[serde(rename_all = "camelCase")]
    Interval {
        every_minutes: i64,
    },
    Daily {
        times: Vec<String>,
    },
    Weekly {
        weekdays: Vec<u32>,
        times: Vec<String>,
    },
    Monthly {
        days: Vec<i32>,
        times: Vec<String>,
    },
    Once {
        at: String,
    },
    Cron {
        expr: String,
    },
}

impl JobSchedule {
    fn validate_and_normalize(&self) -> Result<Self, String> {
        match self {
            Self::Manual => Ok(Self::Manual),
            Self::Interval { every_minutes } => {
                if !(5..=MAX_INTERVAL_MINUTES).contains(every_minutes) {
                    return Err(format!(
                        "interval 调度要求 every_minutes 在 5 到 {MAX_INTERVAL_MINUTES} 之间。"
                    ));
                }
                Ok(Self::Interval {
                    every_minutes: *every_minutes,
                })
            }
            Self::Daily { times } => Ok(Self::Daily {
                times: normalize_times(times)?,
            }),
            Self::Weekly { weekdays, times } => {
                let w = normalize_weekdays(weekdays)?;
                Ok(Self::Weekly {
                    weekdays: w,
                    times: normalize_times(times)?,
                })
            }
            Self::Monthly { days, times } => {
                let d = normalize_month_days(days)?;
                Ok(Self::Monthly {
                    days: d,
                    times: normalize_times(times)?,
                })
            }
            Self::Once { at } => {
                let normalized = normalize_local_datetime(at)
                    .ok_or_else(|| format!("once.at 格式必须为 YYYY-MM-DDTHH:MM: {at}"))?;
                Ok(Self::Once { at: normalized })
            }
            Self::Cron { expr } => {
                let trimmed = expr.trim().to_string();
                CronExpr::parse(&trimmed)?;
                Ok(Self::Cron { expr: trimmed })
            }
        }
    }

    pub(crate) fn label(&self) -> String {
        match self {
            Self::Manual => "仅手动".to_string(),
            Self::Interval { every_minutes } => {
                if *every_minutes <= 0 {
                    "仅手动".to_string()
                } else if *every_minutes % 60 == 0 {
                    format!("每 {} 小时", *every_minutes / 60)
                } else {
                    format!("每 {every_minutes} 分钟")
                }
            }
            Self::Daily { times } => format!("每天 {}", times.join("、")),
            Self::Weekly { weekdays, times } => {
                let w_label = if weekdays.as_slice() == [1, 2, 3, 4, 5] {
                    "工作日".to_string()
                } else if weekdays.as_slice() == [6, 7] {
                    "周末".to_string()
                } else {
                    let s: String = weekdays.iter().map(|&d| short_weekday_name(d)).collect();
                    format!("每周{s}")
                };
                format!("{w_label} {}", times.join("、"))
            }
            Self::Monthly { days, times } => {
                format!(
                    "每月 {} {}",
                    month_day_labels(days).join("、"),
                    times.join("、")
                )
            }
            Self::Once { at } => {
                if let Some(dt) = parse_local_naive_datetime(at) {
                    format!("{} 单次", dt.format("%m/%d %H:%M"))
                } else {
                    format!("{at} 单次")
                }
            }
            Self::Cron { expr } => expr.split_whitespace().collect::<Vec<_>>().join(" "),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct JobModel {
    model: String,
    effort: String,
    wire_api: String,
    #[serde(rename = "providerID", skip_serializing_if = "Option::is_none")]
    provider_id: Option<uuid::Uuid>,
    #[serde(rename = "baseURL")]
    base_url: String,
}

#[derive(Deserialize)]
struct JobModels {
    created: JobModel,
    selected: Option<JobModel>,
}

// 桌面端按调用会话解析网关和协议，工具参数只允许指定模型名。
async fn job_models(caller: &Caller, tool: &str, raw: &JsonValue) -> Result<JobModels, String> {
    let model = match raw.get("model") {
        None => "",
        Some(value) => value.as_str().ok_or("model 必须是字符串")?.trim(),
    };
    let reply = caller.forward(tool, &json!({"model": model})).await?;
    serde_json::from_str(&reply).map_err(|_| "无法读取调用会话的模型配置".into())
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ScheduledJob {
    pub(crate) id: String,
    pub(crate) title: String,
    pub(crate) schedule: JobSchedule,
    pub(crate) constraints: JobConstraints,
    pub(crate) prompt: String,
    pub(crate) scratch: String,
    created_model: Option<JobModel>,
    selected_model: Option<JobModel>,
    pub(crate) enabled: bool,
    /// ISO 8601(UTC,不带小数秒)
    pub(crate) schedule_updated_at: Option<String>,
    pub(crate) last_scheduled_run_at: Option<String>,
    pub(crate) last_run_at: Option<String>,
    pub(crate) completed_at: Option<String>,
    pub(crate) last_result: Option<String>,
    last_run: Option<JsonValue>,
    /// 绑定的空间编号:任务轮写这个空间的 `data/`(岛在运行时往提示词前补空间目录与约定)。空串不写进文件。
    pub(crate) space: String,
    /// 上报:true = 跑出结果交给主会话转告;false = 只记在首页。缺省 true,为 true 时不写进文件。
    pub(crate) report: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawScheduledJob {
    id: String,
    title: String,
    schedule: JobSchedule,
    #[serde(default)]
    constraints: JobConstraints,
    prompt: String,
    #[serde(default)]
    scratch: String,
    created_model: Option<JobModel>,
    selected_model: Option<JobModel>,
    #[serde(default = "enabled_by_default")]
    enabled: bool,
    #[serde(default)]
    schedule_updated_at: Option<String>,
    #[serde(default)]
    last_scheduled_run_at: Option<String>,
    #[serde(default)]
    last_run_at: Option<String>,
    #[serde(default)]
    completed_at: Option<String>,
    #[serde(default)]
    last_result: Option<String>,
    #[serde(default)]
    last_run: Option<JsonValue>,
    #[serde(default)]
    space: String,
    #[serde(default = "enabled_by_default")]
    report: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct WireScheduledJob<'a> {
    id: &'a str,
    title: &'a str,
    schedule: &'a JobSchedule,
    #[serde(skip_serializing_if = "JobConstraints::is_empty")]
    constraints: &'a JobConstraints,
    prompt: &'a str,
    scratch: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    created_model: &'a Option<JobModel>,
    #[serde(skip_serializing_if = "Option::is_none")]
    selected_model: &'a Option<JobModel>,
    enabled: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    schedule_updated_at: &'a Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    last_scheduled_run_at: &'a Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    last_run_at: &'a Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    completed_at: &'a Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    last_result: &'a Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    last_run: &'a Option<JsonValue>,
    #[serde(skip_serializing_if = "str::is_empty")]
    space: &'a str,
    #[serde(skip_serializing_if = "is_true")]
    report: &'a bool,
}

fn is_true(value: &&bool) -> bool {
    **value
}

impl<'de> Deserialize<'de> for ScheduledJob {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = RawScheduledJob::deserialize(deserializer)?;
        let schedule = raw
            .schedule
            .validate_and_normalize()
            .map_err(serde::de::Error::custom)?;
        let constraints = raw
            .constraints
            .validated()
            .map_err(serde::de::Error::custom)?;
        Ok(Self {
            id: raw.id,
            title: raw.title,
            schedule,
            constraints,
            prompt: raw.prompt,
            scratch: raw.scratch,
            created_model: raw.created_model,
            selected_model: raw.selected_model,
            enabled: raw.enabled,
            schedule_updated_at: raw.schedule_updated_at,
            last_scheduled_run_at: raw.last_scheduled_run_at,
            last_run_at: raw.last_run_at,
            completed_at: raw.completed_at,
            last_result: raw.last_result,
            last_run: raw.last_run,
            space: raw.space,
            report: raw.report,
        })
    }
}

impl Serialize for ScheduledJob {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        WireScheduledJob {
            id: &self.id,
            title: &self.title,
            schedule: &self.schedule,
            constraints: &self.constraints,
            prompt: &self.prompt,
            scratch: &self.scratch,
            created_model: &self.created_model,
            selected_model: &self.selected_model,
            enabled: self.enabled,
            schedule_updated_at: &self.schedule_updated_at,
            last_scheduled_run_at: &self.last_scheduled_run_at,
            last_run_at: &self.last_run_at,
            completed_at: &self.completed_at,
            last_result: &self.last_result,
            last_run: &self.last_run,
            space: &self.space,
            report: &self.report,
        }
        .serialize(serializer)
    }
}

fn enabled_by_default() -> bool {
    true
}

impl ScheduledJob {
    pub(crate) fn schedule_label(&self) -> String {
        self.schedule.label()
    }

    fn schedule_anchor(&self) -> Option<DateTime<Local>> {
        [&self.last_scheduled_run_at, &self.schedule_updated_at]
            .into_iter()
            .filter_map(|t| t.as_deref().and_then(parse_iso_to_local))
            .max()
    }

    /// 单次任务的时刻已经用掉或过去了:要再启动得先给它一个新时刻。
    fn needs_new_time(&self, now: DateTime<Local>) -> bool {
        let JobSchedule::Once { at } = &self.schedule else {
            return false;
        };
        self.completed_at.is_some() || parse_local_datetime(at).is_none_or(|t| t <= now)
    }

    /// 按规则算的下一个计划时刻。错过了要不要补、静默时段推迟到什么时候,由岛的调度器决定。
    pub(crate) fn next_fire_local(&self, now: DateTime<Local>) -> Option<DateTime<Local>> {
        if (!self.enabled && self.id != PROACTIVE_CHECK_ID)
            || (matches!(self.schedule, JobSchedule::Once { .. }) && self.completed_at.is_some())
        {
            return None;
        }
        let anchor = self.schedule_anchor();
        if let JobSchedule::Interval { every_minutes } = &self.schedule {
            let step = Duration::minutes(*every_minutes);
            let from = anchor.map_or(now + step, |a| now.max(a + step));
            return first_allowed_moment(from, &self.constraints);
        }
        let after = anchor.map_or(now, |a| now.max(a));
        first_slot(&self.schedule, &self.constraints, after)
    }
}

/// 从 `now` 往后还有没有能跑的时刻。
fn has_future(schedule: &JobSchedule, constraints: &JobConstraints, now: DateTime<Local>) -> bool {
    match schedule {
        JobSchedule::Manual => true,
        JobSchedule::Interval { every_minutes } => {
            first_allowed_moment(now + Duration::minutes(*every_minutes), constraints).is_some()
        }
        _ => first_slot(schedule, constraints, now).is_some(),
    }
}

/// 新建、改规则与重新启用时拦下永远不会跑的任务。
fn check_has_future(schedule: &JobSchedule, constraints: &JobConstraints) -> Result<(), String> {
    let now = Local::now();
    if let JobSchedule::Once { at } = schedule
        && parse_local_datetime(at).is_none_or(|t| t <= now)
    {
        return Err(format!(
            "schedule.at「{at}」已经过去了,现在是 {},请给将来的时刻。",
            now.format("%Y-%m-%dT%H:%M")
        ));
    }
    if has_future(schedule, constraints, now) {
        Ok(())
    } else {
        Err("按这些条件没有能跑的时间:检查不执行的日期与星期、时段和有效期。".to_string())
    }
}

// MARK: - 日期/时间与 Cron 引擎

fn now_utc_iso() -> String {
    Utc::now().format("%Y-%m-%dT%H:%M:%SZ").to_string()
}

fn parse_iso_to_local(s: &str) -> Option<DateTime<Local>> {
    DateTime::parse_from_rfc3339(s)
        .ok()
        .map(|dt| dt.with_timezone(&Local))
}

fn local_from_naive(naive: NaiveDateTime) -> Option<DateTime<Local>> {
    Local
        .from_local_datetime(&naive)
        .earliest()
        .or_else(|| Local.from_local_datetime(&naive).latest())
}

pub(crate) fn parse_clock(text: &str) -> Option<(u32, u32)> {
    let trimmed = text.trim();
    let (hs, ms) = trimmed.split_once(':')?;
    if !(1..=2).contains(&hs.len())
        || ms.len() != 2
        || !hs.bytes().all(|b| b.is_ascii_digit())
        || !ms.bytes().all(|b| b.is_ascii_digit())
    {
        return None;
    }
    let h: u32 = hs.parse().ok()?;
    let m: u32 = ms.parse().ok()?;
    (h <= 23 && m <= 59).then_some((h, m))
}

fn format_clock(h: u32, m: u32) -> String {
    format!("{h:02}:{m:02}")
}

fn parse_ymd(text: &str) -> Option<NaiveDate> {
    let bytes = text.as_bytes();
    let shaped = bytes.len() == 10
        && bytes.iter().enumerate().all(|(i, b)| {
            if i == 4 || i == 7 {
                *b == b'-'
            } else {
                b.is_ascii_digit()
            }
        });
    if !shaped {
        return None;
    }
    NaiveDate::parse_from_str(text, "%Y-%m-%d")
        .ok()
        .filter(|d| (1970..=2100).contains(&d.year()))
}

fn parse_date_range(token: &str) -> Option<(&str, &str)> {
    let (a, b) = token.split_once("..")?;
    if b.contains("..") || parse_ymd(a).is_none() || parse_ymd(b).is_none() || a > b {
        return None;
    }
    Some((a, b))
}

fn validate_exclude_date_token(token: &str) -> bool {
    if token.contains("..") {
        parse_date_range(token).is_some()
    } else {
        parse_ymd(token).is_some()
    }
}

fn parse_local_naive_datetime(text: &str) -> Option<NaiveDateTime> {
    let (d_str, t_str) = text.split_once('T')?;
    let date = parse_ymd(d_str)?;
    let (h, m) = parse_clock(t_str)?;
    let time = NaiveTime::from_hms_opt(h, m, 0)?;
    Some(NaiveDateTime::new(date, time))
}

fn parse_local_datetime(text: &str) -> Option<DateTime<Local>> {
    local_from_naive(parse_local_naive_datetime(text)?)
}

fn normalize_local_datetime(text: &str) -> Option<String> {
    let dt = parse_local_naive_datetime(text)?;
    Some(dt.format("%Y-%m-%dT%H:%M").to_string())
}

fn normalize_times(raw: &[String]) -> Result<Vec<String>, String> {
    if raw.is_empty() {
        return Err("times 不能为空。".to_string());
    }
    let mut set = BTreeSet::new();
    for t in raw {
        let (h, m) =
            parse_clock(t).ok_or_else(|| format!("times 包含非法时刻「{t}」，应为 HH:MM。"))?;
        set.insert(format_clock(h, m));
    }
    if set.len() > 8 {
        return Err("单日最多支持 8 个时刻。".to_string());
    }
    Ok(set.into_iter().collect())
}

fn normalize_weekdays(raw: &[u32]) -> Result<Vec<u32>, String> {
    if raw.is_empty() {
        return Err("weekdays 不能为空。".to_string());
    }
    let mut set = BTreeSet::new();
    for &w in raw {
        if !(1..=7).contains(&w) {
            return Err(format!("weekdays 必须在 1..7 之间: {w}"));
        }
        set.insert(w);
    }
    Ok(set.into_iter().collect())
}

fn normalize_month_days(raw: &[i32]) -> Result<Vec<i32>, String> {
    if raw.is_empty() {
        return Err("days 不能为空。".to_string());
    }
    let mut pos = BTreeSet::new();
    let mut has_last = false;
    for &d in raw {
        if d == -1 {
            has_last = true;
        } else if (1..=31).contains(&d) {
            pos.insert(d);
        } else {
            return Err(format!("days 必须在 1..31 或 -1(月末)之间: {d}"));
        }
    }
    let mut out: Vec<i32> = pos.into_iter().collect();
    if has_last {
        out.push(-1);
    }
    Ok(out)
}

/// 每月的日子按连着的几天合并;最后一天单独一段。`days` 已排好序,-1 在末尾。
fn month_day_labels(days: &[i32]) -> Vec<String> {
    let mut runs: Vec<(i32, i32)> = Vec::new();
    for &day in days.iter().filter(|d| **d > 0) {
        match runs.last_mut() {
            Some((_, end)) if *end == day - 1 => *end = day,
            _ => runs.push((day, day)),
        }
    }
    let mut labels: Vec<String> = runs
        .into_iter()
        .map(|(a, b)| {
            if a == b {
                format!("{a} 日")
            } else {
                format!("{a} 到 {b} 日")
            }
        })
        .collect();
    if days.contains(&-1) {
        labels.push("最后一天".to_string());
    }
    labels
}

fn short_weekday_name(iso: u32) -> &'static str {
    match iso {
        1 => "一",
        2 => "二",
        3 => "三",
        4 => "四",
        5 => "五",
        6 => "六",
        7 => "日",
        _ => "",
    }
}

fn last_day_of_month(date: NaiveDate) -> u32 {
    let (y, m) = (date.year(), date.month());
    let next = if m == 12 {
        NaiveDate::from_ymd_opt(y + 1, 1, 1)
    } else {
        NaiveDate::from_ymd_opt(y, m + 1, 1)
    };
    next.and_then(|d| d.pred_opt()).map_or(31, |d| d.day())
}

/// 只认 1~4 位 ASCII 数字:正负号和超长数字两侧都拒绝。
fn cron_number(text: &str) -> Option<u32> {
    ((1..=4).contains(&text.len()) && text.bytes().all(|b| b.is_ascii_digit()))
        .then(|| text.parse().ok())
        .flatten()
}

struct CronExpr {
    /// 命中的那天里的触发时刻(分钟数,升序)
    slots: Vec<u32>,
    dom_values: BTreeSet<u32>,
    dom_last: bool,
    dom_wildcard: bool,
    months: BTreeSet<u32>,
    weekdays: BTreeSet<u32>,
    dow_wildcard: bool,
}

impl CronExpr {
    fn parse(expr: &str) -> Result<Self, String> {
        let parts: Vec<&str> = expr.split_whitespace().collect();
        if parts.len() != 5 {
            return Err("Cron 需要 5 段：分 时 日 月 周。".to_string());
        }
        let (mins, _) = Self::parse_field(parts[0], 0, 59, false)
            .ok_or_else(|| "Cron 第 1 段（分）格式有误，范围 0-59。".to_string())?;
        let (hrs, _) = Self::parse_field(parts[1], 0, 23, false)
            .ok_or_else(|| "Cron 第 2 段（时）格式有误，范围 0-23。".to_string())?;
        let (dom_values, dom_last) = Self::parse_field(parts[2], 1, 31, true)
            .ok_or_else(|| "Cron 第 3 段（日）格式有误，范围 1-31 或 L。".to_string())?;
        let (months, _) = Self::parse_field(parts[3], 1, 12, false)
            .ok_or_else(|| "Cron 第 4 段（月）格式有误，范围 1-12。".to_string())?;
        let (raw_dows, _) = Self::parse_field(parts[4], 0, 7, false)
            .ok_or_else(|| "Cron 第 5 段（周）格式有误，范围 0-7。".to_string())?;
        let weekdays = raw_dows
            .into_iter()
            .map(|d| if d == 0 { 7 } else { d })
            .collect();
        let slots: Vec<u32> = hrs
            .iter()
            .flat_map(|h| mins.iter().map(move |m| h * 60 + m))
            .collect();
        if slots.len() > 1 {
            let wrapped = slots.iter().skip(1).copied().chain([slots[0] + 1_440]);
            if slots.iter().zip(wrapped).any(|(a, b)| b - a < 5) {
                return Err("Cron 两次触发至少隔 5 分钟。".to_string());
            }
        }
        Ok(Self {
            slots,
            dom_values,
            dom_last,
            dom_wildcard: parts[2] == "*",
            months,
            weekdays,
            dow_wildcard: parts[4] == "*",
        })
    }

    fn parse_field(
        field: &str,
        min: u32,
        max: u32,
        allow_last: bool,
    ) -> Option<(BTreeSet<u32>, bool)> {
        let mut values = BTreeSet::new();
        let mut has_last = false;
        for part in field.split(',') {
            let p = part.trim();
            if p.is_empty() {
                return None;
            }
            if allow_last && p.eq_ignore_ascii_case("L") {
                has_last = true;
                continue;
            }
            let (base, step) = match p.split_once('/') {
                Some((b, s)) => {
                    if s.contains('/') {
                        return None;
                    }
                    let step_val = cron_number(s)?;
                    if step_val == 0 {
                        return None;
                    }
                    (b, Some(step_val))
                }
                None => (p, None),
            };
            let step_val = step.unwrap_or(1);
            let (lo, hi) = if base == "*" {
                (min, max)
            } else if let Some((a, b)) = base.split_once('-') {
                let lo = cron_number(a)?;
                let hi = cron_number(b)?;
                if lo > hi || lo < min || hi > max {
                    return None;
                }
                (lo, hi)
            } else {
                let v = cron_number(base)?;
                if v < min || v > max {
                    return None;
                }
                (v, if step.is_some() { max } else { v })
            };
            let mut cur = lo;
            while cur <= hi {
                values.insert(cur);
                cur += step_val;
            }
        }
        if values.is_empty() && !has_last {
            return None;
        }
        Some((values, has_last))
    }

    fn matches_day(&self, day: NaiveDate) -> bool {
        if !self.months.contains(&day.month()) {
            return false;
        }
        let dom = day.day();
        let last = last_day_of_month(day);
        let dom_ok = self.dom_values.contains(&dom) || (self.dom_last && dom == last);
        let dow_ok = self.weekdays.contains(&day.weekday().number_from_monday());
        if self.dom_wildcard && self.dow_wildcard {
            true
        } else if self.dom_wildcard {
            dow_ok
        } else if self.dow_wildcard {
            dom_ok
        } else {
            dom_ok || dow_ok
        }
    }
}

/// 往后最多找这么多天:够跨过两个闰年。
const HORIZON_DAYS: usize = 2_930;

fn moment(day: NaiveDate, minute: u32) -> Option<DateTime<Local>> {
    local_from_naive(day.and_hms_opt(minute / 60, minute % 60, 0)?)
}

/// 从 `from` 那天(或生效日,取晚的)起逐天找,过了截止日期就停。
fn each_day(
    from: NaiveDate,
    constraints: &JobConstraints,
    mut hit: impl FnMut(NaiveDate) -> Option<DateTime<Local>>,
) -> Option<DateTime<Local>> {
    let start = constraints.start_date.as_deref().and_then(parse_ymd);
    let end = constraints.end_date.as_deref().and_then(parse_ymd);
    start
        .map_or(from, |s| s.max(from))
        .iter_days()
        .take(HORIZON_DAYS)
        .take_while(|day| end.is_none_or(|e| *day <= e))
        .find_map(&mut hit)
}

fn first_allowed_moment(
    from: DateTime<Local>,
    constraints: &JobConstraints,
) -> Option<DateTime<Local>> {
    each_day(from.date_naive(), constraints, |day| {
        if !constraints.allows_date(day) {
            return None;
        }
        let earliest = moment(day, 0)?.max(from);
        if constraints.allows_minute(earliest.hour() * 60 + earliest.minute()) {
            return Some(earliest);
        }
        let (opening, _) = constraints.active_hours.as_ref()?.bounds()?;
        moment(day, opening).filter(|t| *t > earliest)
    })
}

fn first_slot(
    schedule: &JobSchedule,
    constraints: &JobConstraints,
    after: DateTime<Local>,
) -> Option<DateTime<Local>> {
    let cron = match schedule {
        JobSchedule::Manual | JobSchedule::Interval { .. } => return None,
        JobSchedule::Once { at } => {
            return parse_local_datetime(at).filter(|t| {
                *t > after
                    && constraints.allows_date(t.date_naive())
                    && constraints.allows_minute(t.hour() * 60 + t.minute())
            });
        }
        JobSchedule::Cron { expr } => Some(CronExpr::parse(expr).ok()?),
        _ => None,
    };
    let minutes = match &cron {
        Some(cron) => cron.slots.clone(),
        None => schedule_minutes(schedule),
    };
    each_day(after.date_naive(), constraints, |day| {
        let matches = match &cron {
            Some(cron) => cron.matches_day(day),
            None => day_matches_schedule(day, schedule),
        };
        if !matches || !constraints.allows_date(day) {
            return None;
        }
        minutes
            .iter()
            .filter(|m| constraints.allows_minute(**m))
            .filter_map(|m| moment(day, *m))
            .find(|slot| *slot > after)
    })
}

fn day_matches_schedule(day: NaiveDate, schedule: &JobSchedule) -> bool {
    match schedule {
        JobSchedule::Daily { .. } => true,
        JobSchedule::Weekly { weekdays, .. } => {
            weekdays.contains(&day.weekday().number_from_monday())
        }
        JobSchedule::Monthly { days, .. } => {
            let dom = day.day() as i32;
            let last = last_day_of_month(day) as i32;
            days.contains(&dom) || (days.contains(&-1) && dom == last)
        }
        _ => false,
    }
}

fn schedule_minutes(schedule: &JobSchedule) -> Vec<u32> {
    let raw = match schedule {
        JobSchedule::Daily { times }
        | JobSchedule::Weekly { times, .. }
        | JobSchedule::Monthly { times, .. } => times.as_slice(),
        _ => return Vec::new(),
    };
    let mut out: Vec<u32> = raw
        .iter()
        .filter_map(|t| parse_clock(t))
        .map(|(h, m)| h * 60 + m)
        .collect();
    out.sort_unstable();
    out
}

/// 与岛上 `JobStore.slug` 同一规则:小写,非字母数字换成连字符并折叠,取前 24 个字,再接 4 位随机后缀。
pub(crate) fn slug(title: &str) -> String {
    let base: String = title
        .to_lowercase()
        .chars()
        .map(|c| if c.is_alphanumeric() { c } else { '-' })
        .collect();
    let trimmed = base
        .split('-')
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join("-");
    let short: String = if trimmed.is_empty() {
        "job".to_string()
    } else {
        trimmed.chars().take(24).collect()
    };
    let suffix: String = uuid::Uuid::new_v4()
        .simple()
        .to_string()
        .chars()
        .take(4)
        .collect();
    format!("{short}-{suffix}")
}

#[derive(Clone)]
struct BrokenJob {
    raw: JsonValue,
    error: String,
}

impl BrokenJob {
    fn id(&self) -> Option<&str> {
        self.raw.get("id").and_then(JsonValue::as_str)
    }
}

enum LoadState {
    Missing,
    Loaded {
        jobs: Vec<ScheduledJob>,
        /// 解不开的条目与原因:原样留在文件里,`jobs_list` 会列出来
        unparseable: Vec<BrokenJob>,
    },
    Corrupted(String),
}

pub(crate) struct JobStore {
    path: PathBuf,
}

impl JobStore {
    pub(crate) fn default_store() -> Self {
        Self {
            path: wai_home().join("jobs").join("jobs.json"),
        }
    }

    #[cfg(test)]
    pub(crate) fn at(path: PathBuf) -> Self {
        Self { path }
    }

    fn load_state(&self) -> LoadState {
        let data = match std::fs::read(&self.path) {
            Ok(d) => d,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return LoadState::Missing,
            Err(err) => return LoadState::Corrupted(format!("读取失败: {err}")),
        };
        let raw_array: Vec<JsonValue> = match serde_json::from_slice(&data) {
            Ok(JsonValue::Array(items)) => items,
            Ok(_) => return LoadState::Corrupted("顶层必须是 JSON 数组".to_string()),
            Err(err) => return LoadState::Corrupted(format!("JSON 解析失败: {err}")),
        };
        let mut jobs = Vec::new();
        let mut unparseable = Vec::new();
        for (idx, item) in raw_array.into_iter().enumerate() {
            match serde_json::from_value::<ScheduledJob>(item.clone()) {
                Ok(job) => jobs.push(job),
                Err(err) => {
                    tracing::warn!("jobs.json 第 {} 项解析失败，将保留原样: {err}", idx + 1);
                    unparseable.push(BrokenJob {
                        raw: item,
                        error: err.to_string(),
                    });
                }
            }
        }
        LoadState::Loaded { jobs, unparseable }
    }

    pub(crate) fn load(&self) -> Vec<ScheduledJob> {
        match self.load_state() {
            LoadState::Loaded { jobs, .. } => jobs,
            LoadState::Missing | LoadState::Corrupted(_) => Vec::new(),
        }
    }

    fn write_snapshot(
        &self,
        jobs: &[ScheduledJob],
        unparseable: &[BrokenJob],
    ) -> Result<(), String> {
        let mut items: Vec<JsonValue> = Vec::with_capacity(jobs.len() + unparseable.len());
        for job in jobs {
            let v = serde_json::to_value(job).map_err(|e| format!("序列化失败: {e}"))?;
            items.push(v);
        }
        items.extend(unparseable.iter().map(|b| b.raw.clone()));
        let mut data = serde_json::to_vec_pretty(&sort_keys(JsonValue::Array(items)))
            .map_err(|e| format!("序列化失败: {e}"))?;
        data.push(b'\n');
        if let Some(dir) = self.path.parent() {
            std::fs::create_dir_all(dir).map_err(|e| format!("创建目录失败: {e}"))?;
        }
        let tmp = self.path.with_extension("json.tmp");
        std::fs::write(&tmp, &data).map_err(|e| format!("写入失败: {e}"))?;
        std::fs::rename(&tmp, &self.path).map_err(|e| format!("保存失败: {e}"))?;
        Ok(())
    }

    /// 整段「读-改-写」期间持 `jobs.lock` 的文件锁:岛和各会话的内核都写这份文件,
    /// 不加锁会把对方刚写的字段盖掉。拿不到锁文件时照常执行。
    fn locked<T>(&self, body: impl FnOnce() -> T) -> T {
        if let Some(dir) = self.path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        let guard = std::fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .open(self.path.with_extension("lock"))
            .ok();
        if let Some(file) = &guard {
            let _ = file.lock();
        }
        body()
    }

    fn update_checked(
        &self,
        id: &str,
        mutate: impl FnOnce(&mut ScheduledJob) -> Result<(), String>,
    ) -> Result<bool, String> {
        self.locked(|| {
            let (mut jobs, unparseable) = match self.load_state() {
                LoadState::Missing => return Ok(false),
                LoadState::Loaded { jobs, unparseable } => (jobs, unparseable),
                LoadState::Corrupted(msg) => {
                    return Err(format!(
                        "jobs.json 解析失败（为防丢失已有任务，已拒绝写入）：{msg}"
                    ));
                }
            };
            let Some(job) = jobs.iter_mut().find(|j| j.id == id) else {
                return match unparseable.iter().find(|b| b.id() == Some(id)) {
                    Some(broken) => Err(format!(
                        "任务 {id} 的记录解析不了({}),改不了;可以 jobs_remove 后重建。",
                        broken.error
                    )),
                    None => Ok(false),
                };
            };
            mutate(job)?;
            self.write_snapshot(&jobs, &unparseable)?;
            Ok(true)
        })
    }

    fn upsert_checked(&self, job: ScheduledJob) -> Result<(), String> {
        self.locked(|| {
            let (mut jobs, unparseable) = match self.load_state() {
                LoadState::Missing => (Vec::new(), Vec::new()),
                LoadState::Loaded { jobs, unparseable } => (jobs, unparseable),
                LoadState::Corrupted(msg) => {
                    return Err(format!(
                        "jobs.json 解析失败（为防丢失已有任务，已拒绝写入）：{msg}"
                    ));
                }
            };
            match jobs.iter_mut().find(|j| j.id == job.id) {
                Some(existing) => *existing = job,
                None => jobs.push(job),
            }
            self.write_snapshot(&jobs, &unparseable)
        })
    }

    /// 持有调度文件锁直到空间移入废纸篓，避免检查后又启动绑定任务。
    pub(crate) fn remove_space(
        &self,
        space: &str,
        trash: impl FnOnce() -> Result<String, String>,
    ) -> Result<(String, Vec<ScheduledJob>), String> {
        self.locked(|| {
            let (jobs, unparseable) = match self.load_state() {
                LoadState::Loaded { jobs, unparseable } => (jobs, unparseable),
                LoadState::Missing => return Ok((trash()?, Vec::new())),
                LoadState::Corrupted(msg) => return Err(msg),
            };
            let (removed, kept): (Vec<_>, Vec<_>) =
                jobs.into_iter().partition(|j| j.space == space);
            for job in &removed {
                Self::ensure_inactive(job)?;
            }
            let dest = trash()?;
            if !removed.is_empty() {
                self.write_snapshot(&kept, &unparseable)?;
            }
            Ok((dest, removed))
        })
    }

    fn ensure_inactive(job: &ScheduledJob) -> Result<(), String> {
        if job.last_run.as_ref().is_some_and(|run| run["status"] == "running") {
            return Err(format!("请先停止正在运行的任务「{}」", job.title));
        }
        Ok(())
    }

    fn remove_checked(&self, id: &str) -> Result<bool, String> {
        self.locked(|| {
            let (mut jobs, mut unparseable) = match self.load_state() {
                LoadState::Missing => return Ok(false),
                LoadState::Loaded { jobs, unparseable } => (jobs, unparseable),
                LoadState::Corrupted(msg) => {
                    return Err(format!(
                        "jobs.json 解析失败（为防丢失已有任务，已拒绝写入）：{msg}"
                    ));
                }
            };
            for job in jobs.iter().filter(|job| job.id == id) {
                Self::ensure_inactive(job)?;
            }
            let before = jobs.len() + unparseable.len();
            jobs.retain(|j| j.id != id);
            unparseable.retain(|b| b.id() != Some(id));
            if jobs.len() + unparseable.len() == before {
                return Ok(false);
            }
            self.write_snapshot(&jobs, &unparseable)?;
            Ok(true)
        })
    }
}

pub(crate) fn sort_keys(value: JsonValue) -> JsonValue {
    match value {
        JsonValue::Object(map) => {
            let sorted: BTreeMap<String, JsonValue> =
                map.into_iter().map(|(k, v)| (k, sort_keys(v))).collect();
            JsonValue::Object(sorted.into_iter().collect())
        }
        JsonValue::Array(items) => JsonValue::Array(items.into_iter().map(sort_keys).collect()),
        other => other,
    }
}

pub(crate) struct IslandJobs {
    store: JobStore,
    /// 校验 `space` 参数时去找空间文件夹的根目录。
    spaces_root: PathBuf,
}

impl IslandJobs {
    pub(crate) fn new() -> Self {
        Self {
            store: JobStore::default_store(),
            spaces_root: island_spaces::spaces_root(),
        }
    }

    #[cfg(test)]
    pub(crate) fn with_store(store: JobStore) -> Self {
        Self {
            store,
            spaces_root: island_spaces::spaces_root(),
        }
    }

    #[cfg(test)]
    pub(crate) fn with_spaces_root(mut self, root: PathBuf) -> Self {
        self.spaces_root = root;
        self
    }

    /// `space` 参数:要是合法编号且文件夹在。
    fn checked_space(&self, id: &str) -> Result<String, String> {
        if island_spaces::space_dir(&self.spaces_root, id).is_some_and(|dir| dir.is_dir()) {
            Ok(id.to_string())
        } else {
            Err(format!("没有编号为 {id} 的空间(space_list 可查)。"))
        }
    }
}

#[async_trait::async_trait]
impl IslandGroup for IslandJobs {
    async fn call(&self, name: &str, args: &JsonValue, caller: &Caller) -> IslandResult {
        let a = Args(args);
        let own = if caller.role == Some(Role::Job) {
            let id = caller.job_id().ok_or("当前线程未绑定定时任务")?;
            match name {
                "jobs_list" => {}
                "jobs_update"
                    if a.raw_str("id").as_deref() == Some(id) && args["scratch"].is_string() =>
                {
                    check_keys(args, &["id", "scratch"], name)?;
                }
                _ => return Err("任务轮只能查询自身或更新自己的 scratch".into()),
            }
            Some(id)
        } else {
            None
        };
        match name {
            "jobs_list" => self.list(own),
            "jobs_add" => self.add(&a, args, caller).await,
            "jobs_update" => self.update(&a, args, caller).await,
            "jobs_remove" => self.remove(&a),
            // 要让主会话起一轮,只有岛能做。
            "jobs_run" => caller.forward(name, args).await,
            _ => Err(format!("未知工具:{name}")),
        }
    }
}

/// 参数里有不认识的键就报错:悄悄忽略会让人以为写的条件生效了。
fn check_keys(val: &JsonValue, allowed: &[&str], what: &str) -> Result<(), String> {
    let Some(obj) = val.as_object() else {
        return Ok(());
    };
    match obj.keys().find(|k| !allowed.contains(&k.as_str())) {
        Some(key) => Err(format!(
            "{what} 没有参数 {key},可用的是:{}。",
            allowed.join("、")
        )),
        None => Ok(()),
    }
}

const SCHEDULE_KEYS: &[&str] = &[
    "kind",
    "every_minutes",
    "times",
    "weekdays",
    "days",
    "at",
    "expr",
];
const CONSTRAINT_KEYS: &[&str] = &[
    "exclude_dates",
    "exclude_weekdays",
    "active_hours",
    "start_date",
    "end_date",
    "ignore_quiet_hours",
];

/// 文件里的驼峰键换成工具参数的写法:`jobs_list` 列出来的可以原样传回 `jobs_update`。
fn tool_form(val: JsonValue) -> JsonValue {
    let JsonValue::Object(map) = val else {
        return val;
    };
    JsonValue::Object(
        map.into_iter()
            .map(|(k, v)| {
                let mut key = String::new();
                for c in k.chars() {
                    if c.is_ascii_uppercase() {
                        key.push('_');
                    }
                    key.push(c.to_ascii_lowercase());
                }
                (key, tool_form(v))
            })
            .collect(),
    )
}

fn parse_schedule_value(val: &JsonValue) -> Result<JobSchedule, String> {
    let obj = val
        .as_object()
        .ok_or_else(|| "schedule 必须是 JSON 对象。".to_string())?;
    check_keys(val, SCHEDULE_KEYS, "schedule")?;
    let kind = obj
        .get("kind")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| "schedule.kind 不能为空。".to_string())?;
    let schedule = match kind {
        "manual" => JobSchedule::Manual,
        "interval" => {
            let em = obj
                .get("every_minutes")
                .and_then(JsonValue::as_i64)
                .ok_or_else(|| {
                    "schedule.kind=interval 时必须提供整型 every_minutes(>=5)。".to_string()
                })?;
            JobSchedule::Interval { every_minutes: em }
        }
        "daily" => {
            let times = parse_string_array(obj.get("times"), "schedule.times")?;
            JobSchedule::Daily { times }
        }
        "weekly" => {
            let weekdays = parse_u32_array(obj.get("weekdays"), "schedule.weekdays")?;
            let times = parse_string_array(obj.get("times"), "schedule.times")?;
            JobSchedule::Weekly { weekdays, times }
        }
        "monthly" => {
            let days = parse_i32_array(obj.get("days"), "schedule.days")?;
            let times = parse_string_array(obj.get("times"), "schedule.times")?;
            JobSchedule::Monthly { days, times }
        }
        "once" => {
            let at = obj
                .get("at")
                .and_then(JsonValue::as_str)
                .ok_or_else(|| "schedule.kind=once 时必须提供 at (YYYY-MM-DDTHH:MM)。".to_string())?
                .to_string();
            JobSchedule::Once { at }
        }
        "cron" => {
            let expr = obj
                .get("expr")
                .and_then(JsonValue::as_str)
                .ok_or_else(|| "schedule.kind=cron 时必须提供 5 段 expr。".to_string())?
                .to_string();
            JobSchedule::Cron { expr }
        }
        other => return Err(format!("未知 schedule.kind: {other}")),
    };
    schedule.validate_and_normalize()
}

fn parse_constraints_value(val: &JsonValue) -> Result<JobConstraints, String> {
    let obj = val
        .as_object()
        .ok_or_else(|| "constraints 必须是 JSON 对象。".to_string())?;
    check_keys(val, CONSTRAINT_KEYS, "constraints")?;
    let mut c = JobConstraints::default();
    if let Some(v) = obj.get("exclude_dates") {
        c.exclude_dates = parse_string_array(Some(v), "constraints.exclude_dates")?;
    }
    if let Some(v) = obj.get("exclude_weekdays") {
        c.exclude_weekdays = parse_u32_array(Some(v), "constraints.exclude_weekdays")?;
    }
    if let Some(v) = obj.get("active_hours")
        && !v.is_null()
    {
        let ah_obj = v
            .as_object()
            .ok_or_else(|| "constraints.active_hours 必须是对象。".to_string())?;
        check_keys(v, &["start", "end"], "constraints.active_hours")?;
        let start = ah_obj
            .get("start")
            .and_then(JsonValue::as_str)
            .ok_or_else(|| "constraints.active_hours.start 不能为空。".to_string())?
            .to_string();
        let end = ah_obj
            .get("end")
            .and_then(JsonValue::as_str)
            .ok_or_else(|| "constraints.active_hours.end 不能为空。".to_string())?
            .to_string();
        c.active_hours = Some(JobActiveHours { start, end });
    }
    if let Some(v) = obj.get("start_date")
        && !v.is_null()
    {
        c.start_date = Some(
            v.as_str()
                .ok_or_else(|| "constraints.start_date 必须是字符串。".to_string())?
                .to_string(),
        );
    }
    if let Some(v) = obj.get("end_date")
        && !v.is_null()
    {
        c.end_date = Some(
            v.as_str()
                .ok_or_else(|| "constraints.end_date 必须是字符串。".to_string())?
                .to_string(),
        );
    }
    if let Some(v) = obj.get("ignore_quiet_hours") {
        c.ignore_quiet_hours = v
            .as_bool()
            .ok_or_else(|| "constraints.ignore_quiet_hours 必须是布尔值。".to_string())?;
    }
    c.validated()
}

fn parse_string_array(val: Option<&JsonValue>, field: &str) -> Result<Vec<String>, String> {
    let arr = val
        .and_then(JsonValue::as_array)
        .ok_or_else(|| format!("{field} 必须是字符串数组。"))?;
    arr.iter()
        .map(|item| {
            item.as_str()
                .map(str::to_string)
                .ok_or_else(|| format!("{field} 的元素必须是字符串。"))
        })
        .collect()
}

fn parse_u32_array(val: Option<&JsonValue>, field: &str) -> Result<Vec<u32>, String> {
    let arr = val
        .and_then(JsonValue::as_array)
        .ok_or_else(|| format!("{field} 必须是整数数组。"))?;
    arr.iter()
        .map(|item| {
            item.as_u64()
                .and_then(|n| u32::try_from(n).ok())
                .ok_or_else(|| format!("{field} 的元素必须是正整数。"))
        })
        .collect()
}

fn parse_i32_array(val: Option<&JsonValue>, field: &str) -> Result<Vec<i32>, String> {
    let arr = val
        .and_then(JsonValue::as_array)
        .ok_or_else(|| format!("{field} 必须是整数数组。"))?;
    arr.iter()
        .map(|item| {
            item.as_i64()
                .and_then(|n| i32::try_from(n).ok())
                .ok_or_else(|| format!("{field} 的元素必须是整数。"))
        })
        .collect()
}

impl IslandJobs {
    fn list(&self, own: Option<&str>) -> IslandResult {
        let (jobs, broken) = match self.store.load_state() {
            LoadState::Missing => (Vec::new(), Vec::new()),
            LoadState::Loaded { jobs, unparseable } => (jobs, unparseable),
            LoadState::Corrupted(msg) => {
                return Err(format!("jobs.json 解析失败：{msg}"));
            }
        };
        let now = Local::now();
        let mut rows: Vec<JsonValue> = jobs
            .into_iter()
            .filter(|job| own.is_none_or(|id| job.id == id))
            .map(|job| {
                let next_run = job
                    .next_fire_local(now)
                    .map(|dt| dt.format("%Y-%m-%d %H:%M").to_string());
                let mut row = json!({
                    "id": job.id,
                    "title": job.title,
                    "schedule": job.schedule_label(),
                    "schedule_spec": tool_form(json!(job.schedule)),
                    "enabled": job.enabled,
                    "prompt": job.prompt,
                    "scratch": job.scratch,
                });
                if !job.constraints.is_empty() {
                    row["constraints"] = tool_form(json!(job.constraints));
                }
                if let Some(n) = next_run {
                    row["next_run_at"] = json!(n);
                }
                if let Some(t) = job.last_run_at {
                    row["last_run_at"] = json!(t);
                }
                if let Some(t) = job.last_scheduled_run_at {
                    row["last_scheduled_run_at"] = json!(t);
                }
                if let Some(t) = job.completed_at {
                    row["completed_at"] = json!(t);
                }
                if let Some(run) = job.last_run {
                    row["last_run"] = run;
                }
                if let Some(r) = job.last_result {
                    row["last_result"] = json!(r);
                }
                if !job.space.is_empty() {
                    row["space"] = json!(job.space);
                }
                if let Some(model) = job.selected_model.as_ref().or(job.created_model.as_ref()) {
                    row["model"] = json!(model.model);
                    row["effort"] = json!(model.effort);
                    row["wire_api"] = json!(model.wire_api);
                }
                row["report"] = json!(job.report);
                sort_keys(row)
            })
            .collect();
        rows.extend(broken.iter().filter(|_| own.is_none()).map(|b| {
            json!({
                "id": b.id(),
                "title": b.raw.get("title"),
                "error": format!("这条记录解析不了,不会运行:{}", b.error),
            })
        }));
        Ok(serde_json::to_string_pretty(&rows).unwrap_or_else(|_| "[]".to_string()))
    }

    async fn add(&self, a: &Args<'_>, raw: &JsonValue, caller: &Caller) -> IslandResult {
        let (Some(title), Some(prompt)) = (a.str("title"), a.str("prompt")) else {
            return Err("title / prompt 不能为空。".to_string());
        };

        check_keys(
            raw,
            &[
                "title",
                "prompt",
                "schedule",
                "constraints",
                "space",
                "model",
                "report",
            ],
            "jobs_add",
        )?;
        let Some(schedule) = raw.get("schedule") else {
            return Err("缺 schedule。".to_string());
        };
        let schedule = parse_schedule_value(schedule)?;
        let constraints = match raw.get("constraints") {
            Some(value) => parse_constraints_value(value)?,
            None => JobConstraints::default(),
        };
        check_has_future(&schedule, &constraints)?;

        let space = match a.str("space") {
            Some(id) => self.checked_space(&id)?,
            None => String::new(),
        };
        let models = job_models(caller, "jobs_add", raw).await?;
        let now_iso = now_utc_iso();
        let job = ScheduledJob {
            id: slug(&title),
            title: title.clone(),
            schedule,
            constraints,
            prompt,
            scratch: String::new(),
            created_model: Some(models.created),
            selected_model: models.selected,
            enabled: true,
            schedule_updated_at: Some(now_iso),
            last_scheduled_run_at: None,
            last_run_at: None,
            completed_at: None,
            last_result: None,
            last_run: None,
            space,
            report: a.bool("report").unwrap_or(true),
        };
        let (id, label) = (job.id.clone(), job.schedule_label());
        let next_hint = job
            .next_fire_local(Local::now())
            .map(|dt| format!("，首次预计 {}", dt.format("%Y-%m-%d %H:%M")))
            .unwrap_or_default();
        let mut bound = if job.space.is_empty() {
            String::new()
        } else {
            format!("每次运行把结果写进空间 {} 的 data/。", job.space)
        };
        if !job.report {
            bound.push_str("结果不上报,只记在首页。");
        }
        self.store.upsert_checked(job)?;
        Ok(format!(
            "已创建任务「{title}」(id {id}，{label}{next_hint})。它出现在 设置 ▸ 任务。{bound}"
        ))
    }

    async fn update(&self, a: &Args<'_>, raw: &JsonValue, caller: &Caller) -> IslandResult {
        let Some(id) = a.raw_str("id").filter(|s| !s.is_empty()) else {
            return Err("缺 id。".to_string());
        };

        check_keys(
            raw,
            &[
                "id",
                "title",
                "prompt",
                "schedule",
                "constraints",
                "add_exclude_dates",
                "remove_exclude_dates",
                "scratch",
                "enabled",
                "space",
                "model",
                "report",
            ],
            "jobs_update",
        )?;
        // 拿锁和改动前先校验全部入参,错的整次不改。
        let new_schedule = raw.get("schedule").map(parse_schedule_value).transpose()?;
        let new_constraints = raw
            .get("constraints")
            .map(parse_constraints_value)
            .transpose()?;

        let add_excludes = match raw.get("add_exclude_dates") {
            Some(v) => {
                let items = parse_string_array(Some(v), "add_exclude_dates")?;
                for item in &items {
                    if !validate_exclude_date_token(item.trim()) {
                        return Err(format!(
                            "add_exclude_dates 格式错误「{item}」，应为 YYYY-MM-DD 或 YYYY-MM-DD..YYYY-MM-DD。"
                        ));
                    }
                }
                items
                    .into_iter()
                    .map(|s| s.trim().to_string())
                    .collect::<Vec<_>>()
            }
            None => Vec::new(),
        };
        let remove_excludes = match raw.get("remove_exclude_dates") {
            Some(v) => parse_string_array(Some(v), "remove_exclude_dates")?
                .into_iter()
                .map(|s| s.trim().to_string())
                .collect::<Vec<_>>(),
            None => Vec::new(),
        };

        // 传空串 = 解除绑定。
        let space = match a.raw_str("space").map(|s| s.trim().to_string()) {
            Some(s) if s.is_empty() => Some(String::new()),
            Some(s) => Some(self.checked_space(&s)?),
            None => None,
        };

        let now_iso = now_utc_iso();
        let selection = if raw.get("model").is_some() {
            Some(job_models(caller, "jobs_update", raw).await?.selected)
        } else {
            None
        };
        let ok = self.store.update_checked(&id, |job| {
            if let Some(mut selected) = selection {
                // 只换模型时沿用任务的协议和强度，避免改用编辑会话的配置。
                if let (Some(next), Some(current)) = (
                    selected.as_mut(),
                    job.selected_model.as_ref().or(job.created_model.as_ref()),
                ) {
                    next.wire_api.clone_from(&current.wire_api);
                    next.effort.clone_from(&current.effort);
                }
                job.selected_model = selected;
            }
            let now = Local::now();
            let before = job.clone();
            if let Some(t) = a.str("title") {
                job.title = t;
            }
            if let Some(p) = a.str("prompt") {
                job.prompt = p;
            }
            if let Some(schedule) = new_schedule {
                job.schedule = schedule;
            }
            if let Some(constraints) = new_constraints {
                job.constraints = constraints;
            }
            for token in &remove_excludes {
                if !job.constraints.exclude_dates.contains(token) {
                    return Err(format!(
                        "不执行的日期里没有「{token}」,现有:{}。",
                        job.constraints.exclude_dates.join("、")
                    ));
                }
                job.constraints.exclude_dates.retain(|x| x != token);
            }
            for token in &add_excludes {
                if !job.constraints.exclude_dates.contains(token) {
                    job.constraints.exclude_dates.push(token.clone());
                }
            }

            if let Some(s) = a.raw_str("scratch") {
                job.scratch = s.chars().take(2000).collect();
            }
            if let Some(s) = space {
                job.space = s;
            }
            if let Some(report) = a.bool("report") {
                job.report = report;
            }

            let changed = job.schedule != before.schedule || job.constraints != before.constraints;
            if job.schedule != before.schedule
                && (matches!(job.schedule, JobSchedule::Once { .. }) || before.needs_new_time(now))
            {
                // 跑完或过期的单次任务给了新时刻、换了别的节奏,就重新启用。
                job.completed_at = None;
                job.enabled = true;
            }
            if let Some(enabled) = a.bool("enabled") {
                job.enabled = enabled;
            }
            let turned_on = job.enabled && !before.enabled;
            if turned_on && job.needs_new_time(now) {
                return Err(
                    "这条单次任务的时刻已经过了,要再启动请同时传新的 schedule。".to_string()
                );
            }
            if changed || turned_on {
                if job.enabled {
                    check_has_future(&job.schedule, &job.constraints)?;
                }
                job.schedule_updated_at = Some(now_iso.clone());
            }
            Ok(())
        })?;
        if ok {
            let next = self
                .store
                .load()
                .iter()
                .find(|j| j.id == id)
                .and_then(|j| j.next_fire_local(Local::now()))
                .map(|dt| format!("下次预计 {}。", dt.format("%Y-%m-%d %H:%M")))
                .unwrap_or_default();
            Ok(format!("已更新任务 {id}。{next}"))
        } else {
            Err(format!("没有 id 为 {id} 的任务。"))
        }
    }

    fn remove(&self, a: &Args<'_>) -> IslandResult {
        let Some(id) = a.raw_str("id").filter(|s| !s.is_empty()) else {
            return Err("缺 id。".to_string());
        };
        if id == PROACTIVE_CHECK_ID {
            return Err("内置「主动检查」不能删,用 jobs_update enabled=false 关掉。".to_string());
        }
        if self.store.remove_checked(&id)? {
            Ok(format!("已删除任务 {id}。"))
        } else {
            Err(format!("没有 id 为 {id} 的任务。"))
        }
    }
}
