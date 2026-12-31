//! 只记录状态转折和短期关联标签。文件写入不阻塞采集和 HTTP。
use crate::{
    activity::{Activity, Hook},
    now_ms,
    work::Work,
};
use serde_json::{Value, json};
use std::{
    collections::hash_map::RandomState,
    fs::{self, OpenOptions},
    hash::BuildHasher,
    io::{self, Write},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::{OnceLock, mpsc},
};

const MAX_BYTES: u64 = 512 * 1024;
static OUTPUT: OnceLock<mpsc::SyncSender<Value>> = OnceLock::new();
static TAGS: OnceLock<RandomState> = OnceLock::new();

pub fn start(parent: i32) {
    let Some(dir) = std::env::var_os("JUNIMO_RING_LOG_DIR")
        .filter(|d| !d.is_empty())
        .map(PathBuf::from)
    else {
        return;
    };
    let (tx, rx) = mpsc::sync_channel::<Value>(128);
    if std::thread::Builder::new()
        .name("junimo-ring-log".into())
        .spawn(move || {
            let mut warned = false;
            for mut row in rx {
                row["shell"] = json!(parent);
                row["pid"] = json!(std::process::id());
                if append(&dir, &row, MAX_BYTES).is_err() && !warned {
                    eprintln!("Junimo: cannot append ring diagnostics");
                    warned = true;
                }
            }
        })
        .is_ok()
    {
        let _ = OUTPUT.set(tx);
        record("backend_start", json!({}));
    }
}

fn append(dir: &Path, row: &Value, limit: u64) -> io::Result<()> {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(dir)?;
    let file = dir.join("ring-backend.jsonl");
    let mut bytes = serde_json::to_vec(row)?;
    bytes.push(b'\n');
    if fs::symlink_metadata(&file).is_ok_and(|m| m.len() + bytes.len() as u64 > limit) {
        fs::rename(&file, dir.join("ring-backend.jsonl.1"))?;
    }
    OpenOptions::new()
        .append(true)
        .create(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(file)?
        .write_all(&bytes)
}
fn record(event: &str, mut fields: Value) {
    if let Some(tx) = OUTPUT.get() {
        fields["ms"] = json!(now_ms());
        fields["event"] = json!(event);
        let _ = tx.try_send(fields);
    }
}
fn tag(id: &str) -> String {
    format!(
        "{:08x}",
        TAGS.get_or_init(RandomState::new).hash_one(id) as u32
    )
}
fn labels<'a>(ids: impl Iterator<Item = &'a str>) -> Vec<String> {
    let mut out: Vec<_> = ids.map(tag).collect();
    out.sort_unstable();
    out.truncate(12);
    out
}
pub fn hook(h: &Hook) {
    record(
        "hook",
        json!({"kind":h.hook_event_name,"thread":tag(&h.session_id),"turn":tag(&h.turn_id)}),
    )
}

#[derive(Default)]
pub struct Trace {
    last: Option<Value>,
    at: i64,
    writers: Vec<String>,
    routes: Vec<String>,
    source: &'static str,
}
impl Trace {
    pub fn observed(&mut self, work: &Work, writers: &[String], source: &'static str) {
        self.writers = labels(writers.iter().map(String::as_str));
        self.routes = labels(work.active_ids());
        self.source = source;
    }
    pub fn publish(&mut self, model: &Activity, trigger: &str, version: u64) {
        if OUTPUT.get().is_none() {
            return;
        }
        let ms = now_ms();
        let mut state = json!({
            "working":model.snapshot.is_working,"approval":model.snapshot.approval_thread_id.is_some(),
            "status":model.snapshot.status,"writers":self.writers,"work":self.routes,
            "starts":labels(model.active_starts(ms)),"source":self.source
        });
        let changed = self.last.as_ref() != Some(&state);
        if !changed && (0..60000).contains(&(ms - self.at)) {
            return;
        }
        self.at = ms;
        self.last = Some(state.clone());
        state["trigger"] = json!(trigger);
        state["version"] = json!(version);
        record(if changed { "decision" } else { "sample" }, state);
    }
}

// 同一游标可能被重复拉取。每次状态变更只记录首次对外返回的工作态。
pub fn served(version: u64, revision: u64, working: bool, approval: bool) {
    use std::sync::atomic::{AtomicU64, Ordering};
    static LAST: AtomicU64 = AtomicU64::new(0);
    if version > LAST.fetch_max(version, Ordering::Relaxed) {
        record(
            "served",
            json!({"version":version,"revision":revision,"working":working,"approval":approval}),
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::MetadataExt;
    // 写入超过上限后只保留最近两份私有日志，标签能跨同一进程的事件关联且不含原始 ID。
    #[test]
    fn rotation_and_privacy() {
        let temp = tempfile::tempdir().unwrap();
        let id = "private-session-identifier";
        let row = json!({"thread":tag(id)});
        assert_eq!(row["thread"], tag(id));
        for _ in 0..4 {
            append(temp.path(), &row, 30).unwrap()
        }
        assert_eq!(std::fs::read_dir(temp.path()).unwrap().count(), 2);
        for name in ["ring-backend.jsonl", "ring-backend.jsonl.1"] {
            let file = temp.path().join(name);
            assert_eq!(file.metadata().unwrap().mode() & 0o077, 0);
            assert!(!fs::read_to_string(file).unwrap().contains(id));
        }
    }
}
