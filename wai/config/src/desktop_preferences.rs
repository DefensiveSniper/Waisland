//! 桌面端仅替换默认用户层的存储，配置路径仍用于相对路径解析和层级标识。
use std::fs;
use std::io;
use std::path::Path;

use core_foundation::base::CFType;
use core_foundation::base::CFTypeRef;
use core_foundation::base::TCFType;
use core_foundation::string::CFString;
use core_foundation::string::CFStringRef;

const KEY: &str = "wai.userConfig.v1";

unsafe extern "C" {
    fn CFPreferencesCopyAppValue(key: CFStringRef, domain: CFStringRef) -> CFTypeRef;
    fn CFPreferencesSetAppValue(key: CFStringRef, value: CFTypeRef, domain: CFStringRef);
    fn CFPreferencesAppSynchronize(domain: CFStringRef) -> u8;
}

pub(crate) fn preference_string(domain: &CFString, key: &str) -> io::Result<Option<String>> {
    // Copy 返回的对象由 CFType 接管，类型错误时阻止写入覆盖。
    let value = unsafe {
        CFPreferencesCopyAppValue(
            CFString::new(key).as_concrete_TypeRef(),
            domain.as_concrete_TypeRef(),
        )
    };
    if value.is_null() {
        return Ok(None);
    }
    let value = unsafe { CFType::wrap_under_create_rule(value) };
    value
        .downcast::<CFString>()
        .map(|s| Some(s.to_string()))
        .ok_or_else(|| io::Error::other(format!("invalid preference type for {key}")))
}

pub struct DesktopPreferences<'a> {
    path: &'a Path,
    domain: CFString,
}

impl<'a> DesktopPreferences<'a> {
    pub fn for_path(path: &'a Path) -> Option<Self> {
        let domain = std::env::var("WAI_PREFERENCES_DOMAIN").ok()?;
        if domain.is_empty()
            || path
                != std::env::home_dir()?
                    .join(".wai")
                    .join(crate::CONFIG_TOML_FILE)
        {
            return None;
        }
        Some(Self {
            path,
            domain: CFString::new(&domain),
        })
    }

    fn stored(&self) -> io::Result<Option<String>> {
        preference_string(&self.domain, KEY)
    }

    fn save(&self, text: &str) -> io::Result<()> {
        let domain = self.domain.as_concrete_TypeRef();
        // 只提交用户层对应的键，避免覆盖桌面端并发更新的模型设置。
        unsafe {
            CFPreferencesSetAppValue(
                CFString::new(KEY).as_concrete_TypeRef(),
                CFString::new(text).as_CFTypeRef(),
                domain,
            );
            if CFPreferencesAppSynchronize(domain) == 0 {
                return Err(io::Error::other(
                    "cannot synchronize desktop user configuration",
                ));
            }
        }
        if self.stored()?.as_deref() != Some(text) {
            return Err(io::Error::other(
                "desktop user configuration verification failed",
            ));
        }
        Ok(())
    }

    pub fn read(&self) -> io::Result<String> {
        if let Some(text) = self.stored()? {
            return Ok(text);
        }
        if !self.path.try_exists()? {
            return Ok(self.stored()?.unwrap_or_default());
        }
        self.update(|text| Ok((text.to_owned(), None)))
    }

    // 前台与后台进程共用目录锁，串行执行首次迁移和读改写。
    pub fn update<T, E: From<io::Error>>(
        &self,
        edit: impl FnOnce(&str) -> Result<(T, Option<String>), E>,
    ) -> Result<T, E> {
        let parent = self
            .path
            .parent()
            .ok_or_else(|| io::Error::other("missing user directory"))?;
        fs::create_dir_all(parent)?;
        let lock = fs::File::open(parent)?;
        lock.lock()?;
        if unsafe { CFPreferencesAppSynchronize(self.domain.as_concrete_TypeRef()) } == 0 {
            return Err(io::Error::other("cannot refresh desktop user configuration").into());
        }
        let text = match self.stored()? {
            Some(text) => text,
            None if self.path.try_exists()? => self.migrate()?,
            None => String::new(),
        };
        let (result, updated) = edit(&text)?;
        if let Some(updated) = updated {
            self.save(&updated)?;
        }
        Ok(result)
    }

    fn migrate(&self) -> io::Result<String> {
        let source = fs::read_to_string(self.path)?;
        let mut doc = source
            .parse::<toml_edit::DocumentMut>()
            .map_err(io::Error::other)?;
        // 桌面端按用途注入模型，仅移除内置 local 默认项，保留自定义设置。
        if doc.get("model_provider").and_then(|v| v.as_str()) == Some("local") {
            doc.remove("model");
            doc.remove("model_provider");
            if let Some(providers) = doc
                .get_mut("model_providers")
                .and_then(|v| v.as_table_mut())
            {
                providers.remove("local");
                if providers.is_empty() {
                    doc.remove("model_providers");
                }
            }
        }
        if doc.get("personality").and_then(|v| v.as_str()) == Some("pragmatic") {
            doc.remove("personality");
        }
        let text = doc.to_string();
        let config = toml::from_str::<toml::Value>(&text).map_err(io::Error::other)?;
        crate::parse_mcp_servers(&config)?;
        config
            .try_into::<crate::config_toml::ConfigToml>()
            .map_err(io::Error::other)?;
        self.save(&text)?;
        if self.path.symlink_metadata()?.is_file() && fs::read_to_string(self.path)? == source {
            fs::remove_file(self.path)?;
        }
        Ok(text)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn migrate_and_edit_desktop_config() -> io::Result<()> {
        let home = tempfile::tempdir()?;
        let path = home.path().join(crate::CONFIG_TOML_FILE);
        let domain = CFString::new(&format!("wai.tests.userconfig.{}", std::process::id()));
        let prefs = DesktopPreferences {
            path: &path,
            domain,
        };
        fs::write(&path, "[projects")?;
        assert!(prefs.read().is_err());
        assert!(path.exists());
        assert!(prefs.stored()?.is_none());

        fs::write(
            &path,
            r#"
model = "default"
model_provider = "local"
personality = "pragmatic"
[model_providers.local]
name = "Local"
[projects."/work"]
trust_level = "trusted"
[mcp_servers.docs]
command = "docs"
[mcp_servers.docs.tools.send]
approval_mode = "prompt"
[features]
request_permissions_tool = true
"#,
        )?;
        let text = prefs.read()?;
        let config: toml::Value = toml::from_str(&text).map_err(io::Error::other)?;
        assert_eq!(config.as_table().expect("table").len(), 3);
        assert_eq!(
            config["projects"]["/work"]["trust_level"].as_str(),
            Some("trusted")
        );
        assert_eq!(
            config["mcp_servers"]["docs"]["tools"]["send"]["approval_mode"].as_str(),
            Some("prompt")
        );
        assert_eq!(
            config["features"]["request_permissions_tool"].as_bool(),
            Some(true)
        );
        prefs.update::<_, io::Error>(|current| Ok(((), Some(current.replace("true", "false")))))?;
        assert_eq!(prefs.read()?, text.replace("true", "false"));
        assert!(!path.exists());
        unsafe {
            CFPreferencesSetAppValue(
                CFString::new(KEY).as_concrete_TypeRef(),
                std::ptr::null(),
                prefs.domain.as_concrete_TypeRef(),
            );
            CFPreferencesAppSynchronize(prefs.domain.as_concrete_TypeRef());
        }
        Ok(())
    }
}
