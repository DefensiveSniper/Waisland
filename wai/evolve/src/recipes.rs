//! `recipes/<app-slug>/<name>.toml` 的读写。写用 serde→toml,读用 toml→serde,
//! 故与 `tools/evolve/` 原型手写的 TOML 形状一致、可互读。

use std::fs;
use std::path::Path;
use std::path::PathBuf;

use anyhow::Context;
use anyhow::Result;

use crate::model::Recipe;

/// 文件/目录安全的 slug:非字母数字压成 `-`,首尾去 `-`,空则 `misc`。
/// 中文 App 名建议传英文 bundle 名(中文会被压成 `misc`)。
pub fn slug(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut prev_dash = false;
    for ch in s.chars() {
        if ch.is_ascii_alphanumeric() {
            out.push(ch.to_ascii_lowercase());
            prev_dash = false;
        } else if !prev_dash {
            out.push('-');
            prev_dash = true;
        }
    }
    let trimmed = out.trim_matches('-');
    if trimmed.is_empty() {
        "misc".to_string()
    } else {
        trimmed.to_string()
    }
}

/// `<root>/recipes/` 下的 recipe 库。
pub struct RecipeStore {
    root: PathBuf,
}

impl RecipeStore {
    pub fn new(root: &Path) -> Self {
        Self {
            root: root.join("recipes"),
        }
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    /// 写一条 recipe 到 `recipes/<app>/<name>.toml`,返回落盘路径。
    pub fn write(&self, recipe: &Recipe) -> Result<PathBuf> {
        let dir = self.root.join(slug(&recipe.meta.app));
        fs::create_dir_all(&dir)?;
        let path = dir.join(format!("{}.toml", recipe.meta.name));
        let text = toml::to_string(recipe).context("serialize recipe to toml")?;
        fs::write(&path, text)?;
        Ok(path)
    }

    /// 读回一条 recipe。
    pub fn load(&self, app: &str, name: &str) -> Result<Recipe> {
        let path = self.root.join(slug(app)).join(format!("{name}.toml"));
        let text =
            fs::read_to_string(&path).with_context(|| format!("read {}", path.display()))?;
        toml::from_str(&text).context("parse recipe toml")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::Anti;
    use crate::model::Kind;
    use crate::model::Param;
    use crate::model::RecipeMeta;
    use crate::model::Reversibility;
    use crate::model::Run;
    use crate::model::Source;
    use crate::model::Trust;
    use crate::model::Verify;
    use pretty_assertions::assert_eq;

    fn sample_recipe() -> Recipe {
        Recipe {
            meta: RecipeMeta {
                slug: "system-settings.brightness".to_string(),
                name: "brightness".to_string(),
                intent: "把屏幕亮度设到某个值".to_string(),
                app: "System Settings".to_string(),
                reversibility: Reversibility::Reversible,
                trust: Trust::Candidate,
                source: Source::Learned,
                created_from: vec!["ep_abc".to_string()],
                version: 1,
                last_verified: None,
                os_build: None,
            },
            run: Run {
                kind: Kind::Shell,
                script: "osascript -e 'set brightness {{n0}}'".to_string(),
            },
            params: vec![Param {
                name: "n0".to_string(),
                ty: "float".to_string(),
                example: "0.3".to_string(),
            }],
            verify: Verify {
                cmd: "echo PASS".to_string(),
            },
            anti: vec![Anti {
                tried: "brightness-cli".to_string(),
                fails_with: "command not found".to_string(),
                note: "本机未安装".to_string(),
            }],
        }
    }

    #[test]
    fn write_then_load_roundtrips() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let store = RecipeStore::new(dir.path());
        let recipe = sample_recipe();

        let path = store.write(&recipe)?;
        assert!(path.ends_with("recipes/system-settings/brightness.toml"));

        let loaded = store.load("System Settings", "brightness")?;
        assert_eq!(loaded, recipe);
        Ok(())
    }

    #[test]
    fn reversible_with_verify_is_auto_verifiable() {
        let recipe = sample_recipe();
        assert!(recipe.auto_verifiable());
    }

    #[test]
    fn slug_handles_spaces_and_cjk() {
        assert_eq!(slug("System Settings"), "system-settings");
        assert_eq!(slug("Google Chrome"), "google-chrome");
        assert_eq!(slug("备忘录"), "misc");
    }
}
