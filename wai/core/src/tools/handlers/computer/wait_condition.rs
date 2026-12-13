const DEFAULT_TIMEOUT_MS: u64 = 5_000;
const MAX_TIMEOUT_MS: u64 = 10_000;
const POLL_INTERVAL_MS: u64 = 100;

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Condition {
    ElementExists { query: String },
    ValueEquals { element_index: usize, value: String },
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Request {
    pub(crate) condition: Condition,
    pub(crate) timeout_ms: u64,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Sample {
    Matched,
    Pending,
    Unobserved,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Decision {
    Matched,
    Continue { sleep_ms: u64 },
    TimedOut,
    Unobserved,
}

pub(crate) fn parse(
    condition: Option<&str>,
    query: Option<&str>,
    element_index: Option<usize>,
    value: Option<&str>,
    timeout_ms: Option<u64>,
    duration_ms: Option<u64>,
) -> Result<Option<Request>, String> {
    let Some(condition) = condition.map(str::trim).filter(|value| !value.is_empty()) else {
        if timeout_ms.is_some() || query.is_some() || element_index.is_some() || value.is_some() {
            return Err(
                "conditional wait arguments require `condition`: element_exists or value_equals"
                    .to_string(),
            );
        }
        return Ok(None);
    };
    if duration_ms.is_some() {
        return Err("wait cannot combine `condition` with `duration_ms`".to_string());
    }

    let condition = match condition {
        "element_exists" => {
            if element_index.is_some() || value.is_some() {
                return Err(
                    "element_exists accepts `query`, not `element_index` or `value`".to_string(),
                );
            }
            let query = query
                .map(str::trim)
                .filter(|query| !query.is_empty())
                .ok_or("element_exists requires a non-empty `query`")?;
            if query
                .strip_prefix("id:")
                .is_some_and(|id| id.trim().is_empty())
            {
                return Err("identifier query requires a non-empty id after `id:`".into());
            }
            Condition::ElementExists {
                query: query.to_string(),
            }
        }
        "value_equals" => {
            if query.is_some() {
                return Err(
                    "value_equals accepts `element_index` and `value`, not `query`".to_string(),
                );
            }
            Condition::ValueEquals {
                element_index: element_index.ok_or("value_equals requires `element_index`")?,
                value: value
                    .ok_or(
                        "value_equals requires `value` (use an empty string to wait for clearing)",
                    )?
                    .to_string(),
            }
        }
        other => {
            return Err(format!(
                "unknown wait condition `{other}`; expected element_exists or value_equals"
            ));
        }
    };
    Ok(Some(Request {
        condition,
        timeout_ms: timeout_ms.unwrap_or(DEFAULT_TIMEOUT_MS).min(MAX_TIMEOUT_MS),
    }))
}

pub(crate) fn decide(sample: Sample, elapsed_ms: u64, timeout_ms: u64) -> Decision {
    match sample {
        Sample::Matched => Decision::Matched,
        Sample::Unobserved => Decision::Unobserved,
        Sample::Pending if elapsed_ms >= timeout_ms => Decision::TimedOut,
        Sample::Pending => Decision::Continue {
            sleep_ms: POLL_INTERVAL_MS.min(timeout_ms - elapsed_ms),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matched_sample_finishes_immediately() {
        assert_eq!(decide(Sample::Matched, 0, 5_000), Decision::Matched);
    }

    #[test]
    fn pending_sample_times_out_at_budget() {
        assert_eq!(decide(Sample::Pending, 5_000, 5_000), Decision::TimedOut);
        assert_eq!(
            decide(Sample::Pending, 4_950, 5_000),
            Decision::Continue { sleep_ms: 50 }
        );
    }

    #[test]
    fn validates_condition_arguments_and_caps_budget() {
        assert!(parse(None, None, None, None, Some(100), None).is_err());
        assert!(parse(Some("element_exists"), Some(""), None, None, None, None).is_err());
        assert!(parse(Some("value_equals"), None, Some(7), None, None, None).is_err());
        assert!(
            parse(
                Some("element_exists"),
                Some("button"),
                None,
                None,
                None,
                Some(10)
            )
            .is_err()
        );
        let request = parse(
            Some("element_exists"),
            Some("button"),
            None,
            None,
            Some(30_000),
            None,
        )
        .unwrap()
        .unwrap();
        assert_eq!(request.timeout_ms, MAX_TIMEOUT_MS);
    }

    #[test]
    fn identifier_query_requires_a_nonempty_identity() {
        assert!(parse(Some("element_exists"), Some("id: "), None, None, None, None).is_err());
        let request = parse(
            Some("element_exists"),
            Some("id:mx.button"),
            None,
            None,
            None,
            None,
        )
        .unwrap()
        .unwrap();
        assert_eq!(
            request.condition,
            Condition::ElementExists {
                query: "id:mx.button".into()
            }
        );
    }
}
