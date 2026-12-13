//! 联网检索结果缓存与同轮并发去重。
//!
//! 同一查询在 10 分钟内复用成功结果，避免重复触发计费；同一 turn 内的并发重复
//! 请求合并为单次上游调用。错误响应不写入 TTL 缓存。

use std::collections::HashMap;
use std::future::Future;
use std::sync::Mutex;
use std::time::Duration;
use std::time::Instant;

use tokio::sync::watch;

use crate::backend::SearchResponse;

pub(crate) const CACHE_TTL: Duration = Duration::from_secs(10 * 60);
const CACHE_CAPACITY: usize = 256;

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct CacheKey {
    scope: String,
    query: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct InflightKey {
    turn_id: String,
    scope: String,
    query: String,
}

#[derive(Clone, Debug)]
struct CachedEntry {
    response: SearchResponse,
    requested_count: usize,
    cached_at: Instant,
}

#[derive(Clone)]
struct InflightEntry {
    requested_count: usize,
    rx: watch::Receiver<Option<Result<SearchResponse, String>>>,
}

#[derive(Default)]
pub(crate) struct SearchCache {
    entries: Mutex<HashMap<CacheKey, CachedEntry>>,
    in_flight: Mutex<HashMap<InflightKey, InflightEntry>>,
}

struct InflightGuard<'a> {
    cache: &'a SearchCache,
    key: Option<InflightKey>,
}

impl Drop for InflightGuard<'_> {
    fn drop(&mut self) {
        if let Some(key) = self.key.take() {
            let mut guard = self
                .cache
                .in_flight
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            guard.remove(&key);
        }
    }
}

pub(crate) fn normalize_query(query: &str) -> String {
    query
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

fn slice_response(response: &SearchResponse, count: usize) -> SearchResponse {
    let mut cloned = response.clone();
    if cloned.hits.len() > count {
        cloned.hits.truncate(count);
    }
    cloned
}

impl SearchCache {
    pub(crate) fn get_at(
        &self,
        scope: &str,
        query: &str,
        count: usize,
        now: Instant,
    ) -> Option<SearchResponse> {
        let key = CacheKey {
            scope: scope.to_string(),
            query: normalize_query(query),
        };
        let mut entries = self
            .entries
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let entry = entries.get(&key)?;
        if now.saturating_duration_since(entry.cached_at) > CACHE_TTL {
            entries.remove(&key);
            return None;
        }
        if entry.requested_count < count && entry.response.hits.len() < count {
            return None;
        }
        Some(slice_response(&entry.response, count))
    }

    pub(crate) fn put_at(
        &self,
        scope: &str,
        query: &str,
        count: usize,
        response: SearchResponse,
        now: Instant,
    ) {
        let key = CacheKey {
            scope: scope.to_string(),
            query: normalize_query(query),
        };
        let mut entries = self
            .entries
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        entries.retain(|_, v| now.saturating_duration_since(v.cached_at) <= CACHE_TTL);
        if entries.len() >= CACHE_CAPACITY
            && !entries.contains_key(&key)
            && let Some(oldest) = entries
                .iter()
                .min_by_key(|(_, v)| v.cached_at)
                .map(|(k, _)| k.clone())
        {
            entries.remove(&oldest);
        }
        entries.insert(
            key,
            CachedEntry {
                response,
                requested_count: count,
                cached_at: now,
            },
        );
    }

    /// 优先命中 10 分钟缓存；同轮并发相同查询合并到首个在途请求，避免重复计费。
    pub(crate) async fn get_or_execute<F, Fut>(
        &self,
        turn_id: &str,
        scope: &str,
        query: &str,
        count: usize,
        execute: F,
    ) -> Result<SearchResponse, String>
    where
        F: FnOnce() -> Fut,
        Fut: Future<Output = Result<SearchResponse, String>>,
    {
        if let Some(hit) = self.get_at(scope, query, count, Instant::now()) {
            tracing::debug!(scope, "web_search 命中缓存，跳过上游请求");
            return Ok(hit);
        }

        let normalized = normalize_query(query);
        let inflight_key = InflightKey {
            turn_id: turn_id.to_string(),
            scope: scope.to_string(),
            query: normalized,
        };

        let existing_rx = {
            let in_flight = self
                .in_flight
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if let Some(entry) = in_flight.get(&inflight_key)
                && entry.requested_count >= count
            {
                Some(entry.rx.clone())
            } else {
                None
            }
        };

        if let Some(mut rx) = existing_rx {
            tracing::debug!(scope, "web_search 同轮重复查询，等待在途请求合并结果");
            if let Ok(guard) = rx.wait_for(|v| v.is_some()).await
                && let Some(result) = guard.as_ref()
            {
                return result.as_ref().map(|resp| slice_response(resp, count)).map_err(Clone::clone);
            }
            if let Some(hit) = self.get_at(scope, query, count, Instant::now()) {
                return Ok(hit);
            }
        }

        let (tx, rx) = watch::channel(None);
        let _guard = {
            let mut in_flight = self
                .in_flight
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            in_flight.insert(
                inflight_key.clone(),
                InflightEntry {
                    requested_count: count,
                    rx,
                },
            );
            InflightGuard {
                cache: self,
                key: Some(inflight_key),
            }
        };

        let result = execute().await;
        if let Ok(ref resp) = result {
            self.put_at(scope, query, count, resp.clone(), Instant::now());
        }
        let _ = tx.send(Some(result.clone()));
        result
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;
    use std::sync::atomic::AtomicUsize;
    use std::sync::atomic::Ordering;

    use pretty_assertions::assert_eq;
    use tokio::sync::Notify;

    use super::*;
    use crate::backend::SearchHit;

    fn sample_response(url: &str) -> SearchResponse {
        SearchResponse::from_hits(
            "google",
            vec![SearchHit {
                title: "Title".to_string(),
                url: url.to_string(),
                snippet: "Snippet".to_string(),
                published_at: None,
                score: None,
                source: "google",
            }],
        )
    }

    #[test]
    fn cache_reuses_normalized_query_within_ttl_and_expires_after_10_minutes() {
        let cache = SearchCache::default();
        let t0 = Instant::now();
        cache.put_at(
            "google,brave",
            "  Rust   Release ",
            8,
            sample_response("https://blog.rust-lang.org"),
            t0,
        );

        let hit = cache
            .get_at("google,brave", "rust release", 5, t0 + Duration::from_secs(599))
            .expect("10 分钟内应命中缓存");
        assert_eq!(hit.hits.len(), 1);
        assert_eq!(hit.hits[0].url, "https://blog.rust-lang.org");

        let expired = cache.get_at(
            "google,brave",
            "rust release",
            5,
            t0 + CACHE_TTL + Duration::from_secs(1),
        );
        assert!(expired.is_none(), "超过 10 分钟应失效");
    }

    #[tokio::test]
    async fn same_turn_parallel_duplicate_queries_coalesce_into_single_call() {
        let cache = Arc::new(SearchCache::default());
        let calls = Arc::new(AtomicUsize::new(0));
        let gate = Arc::new(Notify::new());
        let started = Arc::new(Notify::new());

        let c1 = Arc::clone(&cache);
        let calls1 = Arc::clone(&calls);
        let gate1 = Arc::clone(&gate);
        let started1 = Arc::clone(&started);
        let f1 = tokio::spawn(async move {
            c1.get_or_execute("turn-1", "google", "rust 2026", 8, || async move {
                calls1.fetch_add(1, Ordering::SeqCst);
                started1.notify_one();
                gate1.notified().await;
                Ok(sample_response("https://rust-lang.org"))
            })
            .await
        });

        started.notified().await;

        let c2 = Arc::clone(&cache);
        let calls2 = Arc::clone(&calls);
        let f2 = tokio::spawn(async move {
            c2.get_or_execute("turn-1", "google", "  Rust  2026 ", 8, || async move {
                calls2.fetch_add(1, Ordering::SeqCst);
                Ok(sample_response("https://should-not-run.example"))
            })
            .await
        });

        tokio::task::yield_now().await;
        gate.notify_one();

        let r1 = f1.await.expect("join").expect("ok");
        let r2 = f2.await.expect("join").expect("ok");
        assert_eq!(calls.load(Ordering::SeqCst), 1, "同轮并发重复查询只能打一次上游");
        assert_eq!(r1.hits[0].url, "https://rust-lang.org");
        assert_eq!(r2.hits[0].url, "https://rust-lang.org");
    }

    #[tokio::test]
    async fn failed_searches_are_not_cached() {
        let cache = SearchCache::default();
        let calls = AtomicUsize::new(0);

        let first = cache
            .get_or_execute("turn-1", "google", "flaky", 8, || async {
                calls.fetch_add(1, Ordering::SeqCst);
                Err("transient error".to_string())
            })
            .await;
        assert!(first.is_err());

        let second = cache
            .get_or_execute("turn-2", "google", "flaky", 8, || async {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(sample_response("https://recovered.example"))
            })
            .await
            .expect("失败不应被缓存");
        assert_eq!(calls.load(Ordering::SeqCst), 2);
        assert_eq!(second.hits[0].url, "https://recovered.example");
    }
}
