use serde::Deserialize;
use serde::Serialize;
use std::cmp::Ordering;
use std::fmt;

/// Identifies a callable tool, preserving the namespace split when the model
/// provides one.
#[derive(Clone, Debug, Deserialize, Eq, Hash, PartialEq, Serialize)]
pub struct ToolName {
    pub name: String,
    pub namespace: Option<String>,
}

impl ToolName {
    pub fn new(namespace: Option<String>, name: impl Into<String>) -> Self {
        Self {
            name: name.into(),
            namespace,
        }
    }

    pub fn plain(name: impl Into<String>) -> Self {
        Self {
            name: name.into(),
            namespace: None,
        }
    }

    pub fn namespaced(namespace: impl Into<String>, name: impl Into<String>) -> Self {
        Self {
            name: name.into(),
            namespace: Some(namespace.into()),
        }
    }

    /// 摊平成单个函数名：namespace 去掉尾部 `_`、name 去掉头部 `_`，再用 `__` 相连
    /// （`mcp__waisland__` + `create_reminder` → `mcp__waisland__create_reminder`）。
    /// 无 namespace 时就是裸名。
    ///
    /// 不支持 namespace 工具的线上协议（chat/completions）用它下发函数名；模型回调时
    /// 只带这个摊平名，工具注册表按同一规则反查，两边必须共用这一个函数。
    pub fn flattened_name(&self) -> String {
        match self.namespace.as_deref() {
            Some(namespace) => {
                let namespace = namespace.trim_end_matches('_');
                let name = self.name.trim_start_matches('_');
                format!("{namespace}{FLATTENED_NAME_DELIMITER}{name}")
            }
            None => self.name.clone(),
        }
    }
}

/// [`ToolName::flattened_name`] 里 namespace 与 name 之间的分隔符（与 MCP 工具名约定一致）。
const FLATTENED_NAME_DELIMITER: &str = "__";

impl fmt::Display for ToolName {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match &self.namespace {
            Some(namespace) => write!(f, "{namespace}{}", self.name),
            None => f.write_str(&self.name),
        }
    }
}

impl Ord for ToolName {
    fn cmp(&self, other: &Self) -> Ordering {
        let lhs = match &self.namespace {
            Some(namespace) => (namespace.as_str(), Some(self.name.as_str())),
            None => (self.name.as_str(), None),
        };
        let rhs = match &other.namespace {
            Some(namespace) => (namespace.as_str(), Some(other.name.as_str())),
            None => (other.name.as_str(), None),
        };
        lhs.cmp(&rhs)
    }
}

impl PartialOrd for ToolName {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl From<String> for ToolName {
    fn from(name: String) -> Self {
        Self::plain(name)
    }
}

impl From<&str> for ToolName {
    fn from(name: &str) -> Self {
        Self::plain(name)
    }
}

#[cfg(test)]
mod tests {
    use super::ToolName;
    use pretty_assertions::assert_eq;

    #[test]
    fn flattened_name_joins_namespace_with_double_underscore() {
        assert_eq!(
            ToolName::namespaced("mcp__waisland__", "create_reminder").flattened_name(),
            "mcp__waisland__create_reminder"
        );
        assert_eq!(
            ToolName::namespaced("agents", "spawn_agent").flattened_name(),
            "agents__spawn_agent"
        );
        assert_eq!(ToolName::plain("shell").flattened_name(), "shell");
    }
}
