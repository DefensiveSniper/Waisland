//! 证明 Python 原型(tools/evolve)与 Rust 内核(wai-evolve)互读:
//! 直接用 Rust 侧读回 `~/.wai/evolve/episodes.jsonl`(由 `analyze.py --emit` 落),
//! 重算挣扎→成功并列 top 3。
//!
//! 跑:`cargo run -p wai-evolve --example replay`

use std::cmp::Ordering;
use std::path::PathBuf;

use anyhow::Result;
use wai_evolve::EpisodeStore;
use wai_evolve::struggle;

fn main() -> Result<()> {
    let home = std::env::var("HOME").unwrap_or_default();
    let root = PathBuf::from(home).join(".wai/evolve");
    let store = EpisodeStore::new(&root);

    let eps = store.load_all()?;
    let mut struggles: Vec<_> = eps.iter().filter(|e| struggle::is_struggle_success(e)).collect();
    struggles.sort_by(|a, b| {
        struggle::struggle_magnitude(b)
            .partial_cmp(&struggle::struggle_magnitude(a))
            .unwrap_or(Ordering::Equal)
    });

    println!("Rust wai-evolve 读回 {}", store.path().display());
    println!("  episodes: {}", eps.len());
    println!("  挣扎→成功: {}", struggles.len());
    println!("  top 3(按挣扎度):");
    for e in struggles.iter().take(3) {
        println!(
            "    [{:.1}] {} — {}(失败 {} 次)",
            struggle::struggle_magnitude(e),
            e.app,
            e.intent_raw,
            e.struggle.errors
        );
    }
    Ok(())
}
