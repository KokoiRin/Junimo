use crate::activity::{Approval, Thread, Turn, writer_id};
use rusqlite::{Connection, OpenFlags, params};
use std::{
    collections::{HashMap, HashSet},
    fs,
    os::fd::AsRawFd,
    path::Path,
    time::Duration,
};

pub fn readonly(path: &Path) -> rusqlite::Result<Connection> {
    let db = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    db.busy_timeout(Duration::from_millis(150))?;
    Ok(db)
}
fn locked(path: &Path) -> bool {
    let Ok(file) = fs::File::open(path) else {
        return false;
    };
    // F_GETLK 仅查看是否有其他写进程，不改变原有锁。
    let mut lock = libc::flock {
        l_start: 0,
        l_len: 0,
        l_pid: 0,
        l_type: libc::F_RDLCK as _,
        l_whence: libc::SEEK_SET as _,
    };
    unsafe {
        libc::fcntl(file.as_raw_fd(), libc::F_GETLK, &mut lock) == 0 && lock.l_type == libc::F_WRLCK
    }
}
pub struct Observation {
    pub active_writers: Vec<String>,
    pub waiting: HashSet<String>,
    pub threads: Option<Vec<Thread>>,
}
pub fn observe(
    home: &Path,
    targets: &HashSet<String>,
    requests: &HashMap<String, Approval>,
) -> Observation {
    let mut result = Observation {
        active_writers: Vec::new(),
        waiting: HashSet::new(),
        threads: None,
    };
    let Ok(db) = readonly(&home.join("thread_history_1.sqlite")) else {
        return result;
    };
    let mut writers = HashSet::new();
    for entry in fs::read_dir(home.join("thread-writer-locks"))
        .into_iter()
        .flatten()
        .flatten()
    {
        let name = entry.file_name();
        if let Some(id) = name.to_str().and_then(|n| n.strip_suffix(".lock"))
            && writer_id(id)
            && entry.file_type().is_ok_and(|t| t.is_file())
            && locked(&entry.path())
        {
            writers.insert(id.to_string());
        }
    }
    // 同一次采集的工作态和完成事件读取同一个历史快照。
    let Ok(db) = db.unchecked_transaction() else {
        return result;
    };
    for id in &writers {
        let status = db.query_row(
            "SELECT status FROM thread_turns WHERE thread_id=?1 ORDER BY rollout_ordinal DESC LIMIT 1",
            [id], |r| r.get::<_,String>(0),
        );
        if status.as_deref() != Ok("inProgress") {
            continue;
        }
        result.active_writers.push(id.clone());
        if let Some(r) = requests.get(id)
            && waiting(&db, id, r).unwrap_or(false)
        {
            result.waiting.insert(id.clone());
        }
    }
    result.threads = recent(home, &db, targets).ok();
    result
}
fn waiting(db: &Connection, thread: &str, approval: &Approval) -> rusqlite::Result<bool> {
    db.query_row(
        "SELECT EXISTS(
      SELECT 1 FROM thread_turns t WHERE t.thread_id=?1 AND t.turn_id=?2 AND t.status='inProgress'
      AND t.rollout_ordinal=(SELECT max(rollout_ordinal) FROM thread_turns WHERE thread_id=?1)
      AND NOT EXISTS(SELECT 1 FROM thread_items WHERE thread_id=?1 AND turn_id=?2
         AND item_type IN ('commandExecution','fileChange','mcpToolCall','agentMessage')
         AND completed_at_ms>=?3 AND (started_at_ms IS NULL OR started_at_ms>=?3)))",
        params![thread, approval.turn, approval.since],
        |r| r.get(0),
    )
}
// 只投影标题及终态。排除子任务，回调指定的旧会话不受最近十二项限制。
fn recent(
    home: &Path,
    db: &Connection,
    targets: &HashSet<String>,
) -> rusqlite::Result<Vec<Thread>> {
    let index = readonly(&home.join("state_5.sqlite"))?;
    // 一元 + 让 SQLite 放弃低选择性的 archived/source 索引，沿 updated_at_ms 倒序找到 12 行即停。
    let mut stmt = index.prepare("SELECT id,COALESCE(NULLIF(trim(name),''),NULLIF(trim(preview),''),title,'')
        FROM threads WHERE +archived=0 AND +source IN ('cli','vscode','appServer') ORDER BY updated_at_ms DESC LIMIT 12")?;
    let mut titles = stmt
        .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?
        .collect::<Result<HashMap<_, _>, _>>()?;
    for id in targets {
        titles.entry(id.clone()).or_default();
    }
    let mut query = db.prepare(
        "SELECT turn_id,status,completed_at FROM thread_turns
         WHERE thread_id=?1 ORDER BY rollout_ordinal DESC LIMIT 20",
    )?;
    let mut threads = vec![];
    for (id, title) in titles {
        let turns = query
            .query_map([&id], |row| {
                Ok(Turn {
                    id: row.get(0)?,
                    status: row.get(1)?,
                    completed_at: row.get(2)?,
                })
            })?
            .collect::<Result<Vec<_>, _>>()?;
        threads.push(Thread { id, title, turns });
    }
    // 旧客户端可能保留索引却从未写入轮次表，不能把整批缺失当作空闲。
    if !threads.is_empty() && threads.iter().all(|thread| thread.turns.is_empty()) {
        return Err(rusqlite::Error::QueryReturnedNoRows);
    }
    Ok(threads)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::activity::{Activity, Hook, Kind};
    use std::{
        io::{BufRead, BufReader},
        process::{Command, Stdio},
    };

    // 模拟另一个进程持有写锁，授权后工具落盘会撤灯，写进程退出时残留的进行中记录不能继续点亮绿环。
    #[test]
    fn live_writer() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path();
        let id = "00000000-0000-0000-0000-000000000001";
        let locks = dir.join("thread-writer-locks");
        fs::create_dir(&locks).unwrap();
        let path = locks.join(format!("{id}.lock"));
        let mut child=Command::new("/usr/bin/python3").arg("-c").arg(
            "import fcntl,sys; f=open(sys.argv[1], 'w'); fcntl.lockf(f, fcntl.LOCK_EX); print('ready',flush=True); sys.stdin.read()")
            .arg(path).stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
        let mut ready = String::new();
        BufReader::new(child.stdout.take().unwrap())
            .read_line(&mut ready)
            .unwrap();
        assert_eq!(ready.trim(), "ready");
        let db = Connection::open(dir.join("thread_history_1.sqlite")).unwrap();
        db.execute_batch(
            "CREATE TABLE thread_turns(thread_id,turn_id,status,rollout_ordinal);
         CREATE TABLE thread_items(thread_id,turn_id,item_type,started_at_ms,completed_at_ms);",
        )
        .unwrap();
        db.execute(
            "INSERT INTO thread_turns VALUES(?1,'t','inProgress',1)",
            [id],
        )
        .unwrap();
        let mut model = Activity::default();
        model.hook(
            Hook {
                hook_event_name: Kind::PermissionRequest,
                session_id: id.into(),
                turn_id: "t".into(),
            },
            1000,
        );
        let read = || observe(dir, &HashSet::new(), &model.approvals);
        let initial = read();
        assert!(initial.active_writers == [id] && initial.waiting.contains(id));
        assert!(initial.threads.is_none());
        db.execute(
            "INSERT INTO thread_items VALUES(?1,'t','commandExecution',1100,1500)",
            [id],
        )
        .unwrap();
        assert!(read().waiting.is_empty());
        drop(child.stdin.take());
        assert!(child.wait().unwrap().success());
        assert!(read().active_writers.is_empty())
    }

    // 最近列表排除子任务和归档会话，明确收到回调的旧会话仍应补查，SQL 只读取最新二十轮。
    #[test]
    fn recent_window() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path();
        let state = Connection::open(dir.join("state_5.sqlite")).unwrap();
        state.execute_batch("CREATE TABLE threads(id,name,preview,title,archived,source,updated_at_ms);
          INSERT INTO threads VALUES('a','  ','preview','title',0,'cli',1),('b','','x','',1,'vscode',2),('c','','x','',0,'subagent',3);").unwrap();
        let history = Connection::open_in_memory().unwrap();
        history
            .execute_batch(
                "CREATE TABLE thread_turns(thread_id,turn_id,status,completed_at,rollout_ordinal);",
            )
            .unwrap();
        for i in 0..21 {
            history
                .execute(
                    "INSERT INTO thread_turns VALUES('a',?1,'completed',100,?2)",
                    params![i.to_string(), i],
                )
                .unwrap();
        }
        let rows = recent(dir, &history, &HashSet::from(["old".to_string()])).unwrap();
        assert_eq!(rows.len(), 2);
        assert!(rows.iter().any(|t| t.id == "old"));
        let current = rows.iter().find(|t| t.id == "a").unwrap();
        assert_eq!(current.title, "preview");
        assert_eq!(current.turns.len(), 20);
        assert_eq!(current.turns[0].id, "20");
    }
}
