use std::collections::BTreeMap;

use super::session_scope::ComputerScope;

#[derive(Clone, Debug, Eq, Ord, PartialEq, PartialOrd)]
pub(crate) struct SnapshotKey {
    pub(crate) scope: ComputerScope,
    pub(crate) pid: i32,
}

/// 动作绑定快照失败的原因。
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum BindError {
    /// 本 turn 没读过匹配 `app` 的快照。
    NoMatchingApp,
    /// `app` 匹配多个快照,且活动快照不在其中。
    AmbiguousApp,
    /// element_index 属于另一个 pid 的快照,与显式 `app` 冲突。
    IndexOwnedBy(i32),
}

pub(crate) struct ScopedSnapshotStore<T> {
    active_by_scope: BTreeMap<ComputerScope, SnapshotKey>,
    snapshots: BTreeMap<SnapshotKey, T>,
}

impl<T> ScopedSnapshotStore<T> {
    /// Creates an empty snapshot store.
    pub(crate) fn new() -> Self {
        Self {
            active_by_scope: BTreeMap::new(),
            snapshots: BTreeMap::new(),
        }
    }

    /// Inserts a snapshot and makes it active for its exact turn scope.
    pub(crate) fn insert(&mut self, scope: ComputerScope, pid: i32, snapshot: T) {
        self.prune_stale_turns_for(&scope);
        let key = SnapshotKey {
            scope: scope.clone(),
            pid,
        };
        self.snapshots.insert(key.clone(), snapshot);
        self.active_by_scope.insert(scope, key);
    }

    /// Returns the active snapshot for the current turn scope.
    pub(crate) fn active(&self, scope: &ComputerScope) -> Option<&T> {
        let key = self.active_by_scope.get(scope)?;
        self.snapshots.get(key)
    }

    /// 可变访问当前 turn 的活动快照——元素失效自愈(refetch)需要原地替换已失效的
    /// AX ref 与中心点,见 `computer.rs::with_entry`。
    pub(crate) fn active_mut(&mut self, scope: &ComputerScope) -> Option<&mut T> {
        let key = self.active_by_scope.get(scope)?.clone();
        self.snapshots.get_mut(&key)
    }

    /// 同一进程的界面由各会话共享；状态失效需要覆盖其全部快照。
    pub(crate) fn for_pid_mut(&mut self, pid: i32, mut update: impl FnMut(&mut T)) {
        for (key, snapshot) in &mut self.snapshots {
            if key.pid == pid {
                update(snapshot);
            }
        }
    }

    /// 本 turn 内满足条件的快照所属 pid(按 pid 升序)。
    pub(crate) fn pids_matching(
        &self,
        scope: &ComputerScope,
        pred: impl Fn(&T) -> bool,
    ) -> Vec<i32> {
        self.snapshots
            .iter()
            .filter(|(key, snapshot)| key.scope == *scope && pred(snapshot))
            .map(|(key, _)| key.pid)
            .collect()
    }

    /// 本 turn 某个 pid 的快照(不改变活动快照)。
    pub(crate) fn get(&self, scope: &ComputerScope, pid: i32) -> Option<&T> {
        self.snapshots.get(&SnapshotKey {
            scope: scope.clone(),
            pid,
        })
    }

    /// 当前活动快照的 pid。
    pub(crate) fn active_pid(&self, scope: &ComputerScope) -> Option<i32> {
        self.active_by_scope.get(scope).map(|key| key.pid)
    }

    /// 把本 turn 已读过的某个 app 快照设为活动快照;该 pid 本 turn 没读过则返回 false。
    pub(crate) fn activate(&mut self, scope: &ComputerScope, pid: i32) -> bool {
        let key = SnapshotKey {
            scope: scope.clone(),
            pid,
        };
        if !self.snapshots.contains_key(&key) {
            return false;
        }
        self.active_by_scope.insert(scope.clone(), key);
        true
    }

    /// 按显式 `app` 与 element_index 的归属切换活动快照:`app` 先选定快照;
    /// 下标不在活动快照里时,若恰好属于另一个快照,无 `app` 就切过去,有 `app` 则报冲突。
    pub(crate) fn bind(
        &mut self,
        scope: &ComputerScope,
        app: Option<&dyn Fn(&T) -> bool>,
        owns_index: Option<&dyn Fn(&T) -> bool>,
    ) -> Result<(), BindError> {
        if let Some(matches_app) = app {
            let hits = self.pids_matching(scope, matches_app);
            let chosen = match hits.as_slice() {
                [] => return Err(BindError::NoMatchingApp),
                [pid] => *pid,
                many => match self.active_pid(scope) {
                    Some(active) if many.contains(&active) => active,
                    _ => return Err(BindError::AmbiguousApp),
                },
            };
            self.activate(scope, chosen);
        }
        let Some(owns_index) = owns_index else {
            return Ok(());
        };
        if self.active(scope).is_some_and(owns_index) {
            return Ok(());
        }
        if let [owner] = self.pids_matching(scope, owns_index).as_slice() {
            if app.is_some() {
                return Err(BindError::IndexOwnedBy(*owner));
            }
            self.activate(scope, *owner);
        }
        Ok(())
    }

    /// Removes snapshots from older turns of the same thread.
    fn prune_stale_turns_for(&mut self, scope: &ComputerScope) {
        self.active_by_scope.retain(|candidate, _| {
            candidate.session_id != scope.session_id
                || candidate.thread_id != scope.thread_id
                || candidate.turn_id == scope.turn_id
        });
        self.snapshots.retain(|key, _| {
            key.scope.session_id != scope.session_id
                || key.scope.thread_id != scope.thread_id
                || key.scope.turn_id == scope.turn_id
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scope(turn: &str) -> ComputerScope {
        ComputerScope {
            session_id: "s".to_string(),
            thread_id: "t".to_string(),
            turn_id: turn.to_string(),
            history: None,
            code_mode_cell: None,
            code_first: false,
        }
    }

    #[test]
    fn process_invalidation_reaches_other_threads_only_for_that_process() {
        let mut store = ScopedSnapshotStore::new();
        let first = scope("turn");
        let mut second = first.clone();
        second.thread_id = "other".into();
        store.insert(first.clone(), 10, true);
        store.insert(second.clone(), 10, true);
        store.insert(second.clone(), 20, true);
        store.for_pid_mut(10, |valid| *valid = false);
        assert_eq!(store.get(&first, 10), Some(&false));
        assert_eq!(store.get(&second, 10), Some(&false));
        assert_eq!(store.get(&second, 20), Some(&true));
    }

    #[test]
    fn activate_switches_between_apps_read_this_turn() {
        let mut store = ScopedSnapshotStore::new();
        let turn = scope("turn-1");
        store.insert(turn.clone(), 10, "app-a");
        store.insert(turn.clone(), 20, "app-b");
        assert_eq!(store.active(&turn), Some(&"app-b"));
        assert!(store.activate(&turn, 10));
        assert_eq!(store.active(&turn), Some(&"app-a"));
        assert_eq!(store.active_pid(&turn), Some(10));
        assert!(!store.activate(&turn, 30), "pid not read this turn");
        assert_eq!(store.active_pid(&turn), Some(10));
    }

    #[test]
    fn bind_follows_the_index_owner_without_an_explicit_app() {
        let mut store = ScopedSnapshotStore::new();
        let turn = scope("turn-bind");
        store.insert(turn.clone(), 10, vec![1, 2]);
        store.insert(turn.clone(), 20, vec![3, 4]);
        // 活动快照是后读的 pid 20;下标 2 属于 pid 10 → 切过去。
        assert_eq!(
            store.bind(&turn, None, Some(&|ids: &Vec<usize>| ids.contains(&2))),
            Ok(())
        );
        assert_eq!(store.active_pid(&turn), Some(10));
        // 下标不属于任何快照 → 不动,交给后续报「已失效」。
        assert_eq!(
            store.bind(&turn, None, Some(&|ids: &Vec<usize>| ids.contains(&99))),
            Ok(())
        );
        assert_eq!(store.active_pid(&turn), Some(10));
    }

    #[test]
    fn bind_with_explicit_app_selects_or_rejects() {
        let mut store = ScopedSnapshotStore::new();
        let turn = scope("turn-app");
        store.insert(turn.clone(), 10, vec![1, 2]);
        store.insert(turn.clone(), 20, vec![3, 4]);
        let is_10 = |ids: &Vec<usize>| ids.contains(&1);
        assert_eq!(store.bind(&turn, Some(&is_10), None), Ok(()));
        assert_eq!(store.active_pid(&turn), Some(10));
        // 显式 app 与下标归属冲突:报出归属 pid。
        assert_eq!(
            store.bind(
                &turn,
                Some(&is_10),
                Some(&|ids: &Vec<usize>| ids.contains(&3))
            ),
            Err(BindError::IndexOwnedBy(20))
        );
        // 没读过的 app。
        assert_eq!(
            store.bind(&turn, Some(&|ids: &Vec<usize>| ids.is_empty()), None),
            Err(BindError::NoMatchingApp)
        );
        // 匹配多个:活动快照在其中就用它,否则报歧义。
        assert_eq!(
            store.bind(&turn, Some(&|_: &Vec<usize>| true), None),
            Ok(())
        );
        assert_eq!(store.active_pid(&turn), Some(10));
        let mut other = ScopedSnapshotStore::new();
        for (pid, ids) in [(30, vec![5]), (40, vec![6]), (50, vec![7])] {
            other.insert(turn.clone(), pid, ids);
        }
        assert!(other.activate(&turn, 30));
        let not_30 = |ids: &Vec<usize>| !ids.contains(&5);
        assert_eq!(
            other.bind(&turn, Some(&not_30), None),
            Err(BindError::AmbiguousApp)
        );
    }

    #[test]
    fn pids_matching_is_scoped_to_the_turn() {
        let mut store = ScopedSnapshotStore::new();
        store.insert(scope("turn-1"), 10, "app-a");
        store.insert(scope("turn-2"), 20, "app-b");
        store.insert(scope("turn-2"), 30, "app-c");
        assert_eq!(
            store.pids_matching(&scope("turn-2"), |_| true),
            vec![20, 30]
        );
        assert_eq!(
            store.pids_matching(&scope("turn-2"), |s| *s == "app-c"),
            vec![30]
        );
        assert!(
            store.pids_matching(&scope("turn-1"), |_| true).is_empty(),
            "older turn pruned"
        );
    }
}
