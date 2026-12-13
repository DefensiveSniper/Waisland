//! 后台命令的输出日志:进程转到后台的那一刻把已有输出写进文件,之后边收边追加。
//! 模型和岛都按同一规则算出路径(`$TMPDIR/wai-exec/<线程>/<进程编号>.log`),随时读进度,不必轮询。

use std::fs::File;
use std::fs::OpenOptions;
use std::io::Write;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::Mutex;
use std::time::Duration;
use std::time::SystemTime;

/// 日志保留多久:内核启动时删掉更早的线程目录。
const KEEP_FOR: Duration = Duration::from_secs(7 * 24 * 3600);

#[derive(Clone, Default)]
pub(crate) struct ProcessLog {
    path: Option<PathBuf>,
    file: Arc<Mutex<Option<File>>>,
}

impl ProcessLog {
    pub(crate) fn new(thread_id: &str, process_id: i32) -> Self {
        let path = root().join(thread_id).join(format!("{process_id}.log"));
        Self {
            path: Some(path),
            file: Arc::new(Mutex::new(None)),
        }
    }

    pub(crate) fn path(&self) -> Option<&PathBuf> {
        self.path.as_ref()
    }

    pub(crate) fn is_active(&self) -> bool {
        self.file.lock().map(|file| file.is_some()).unwrap_or(false)
    }

    /// 转到后台:写下已有输出,之后的输出追加。重复调用无害。
    pub(crate) fn activate(&self, existing: &[u8]) {
        let Some(path) = &self.path else { return };
        let Ok(mut slot) = self.file.lock() else { return };
        if slot.is_some() {
            return;
        }
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        if let Ok(mut file) = OpenOptions::new().create(true).truncate(true).write(true).open(path) {
            let _ = file.write_all(existing);
            *slot = Some(file);
        }
    }

    /// 已经转到后台时追加一段输出。
    pub(crate) fn append(&self, chunk: &[u8]) {
        if let Ok(mut slot) = self.file.lock()
            && let Some(file) = slot.as_mut()
        {
            let _ = file.write_all(chunk);
        }
    }
}

fn root() -> PathBuf {
    std::env::temp_dir().join("wai-exec")
}

/// 内核启动时调用:删掉 7 天没动过的线程目录。
pub(crate) fn prune_old_logs() {
    let Ok(entries) = std::fs::read_dir(root()) else { return };
    let now = SystemTime::now();
    for entry in entries.flatten() {
        let old = entry
            .metadata()
            .and_then(|meta| meta.modified())
            .ok()
            .and_then(|modified| now.duration_since(modified).ok())
            .is_some_and(|age| age > KEEP_FOR);
        if old {
            let _ = std::fs::remove_dir_all(entry.path());
        }
    }
}
