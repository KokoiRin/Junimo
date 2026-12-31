use crate::{digest, quota::Quota};
use rusqlite::{Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    fs,
    io::{BufRead, BufReader, Read, Seek, SeekFrom},
    os::unix::fs::DirBuilderExt,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

#[derive(Default, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Snapshot {
    pub is_app_running: Option<bool>,
    is_working: Option<bool>,
    pub weekly_quota: Quota,
    events: Vec<Event>,
    working_observation: Option<Observation>,
}
#[derive(Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
struct Observation {
    observed_at_millis: i64,
    input_at_millis: Option<i64>,
    summary_updated_at_millis: Option<i64>,
}
#[derive(Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
struct Event {
    id: String,
    title: String,
    stopped_at: i64,
    notify_until: i64,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Stop {
    conversation_id: String,
    #[serde(default)]
    termination_reason: String,
    #[serde(default)]
    error: Option<String>,
    #[serde(default)]
    fully_idle: bool,
    artifact_directory_path: Option<String>,
}
#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Marker {
    input_step: Option<i64>,
}
fn input_step(path: PathBuf) -> Option<i64> {
    #[derive(Deserialize)]
    struct Step {
        r#type: String,
        step_index: i64,
    }
    let mut f = fs::File::open(path).ok()?;
    let meta = f.metadata().ok()?;
    if !meta.is_file() {
        return None;
    }
    let mut window = 65536;
    loop {
        let start = meta.len().saturating_sub(window);
        f.seek(SeekFrom::Start(start)).ok()?;
        let mut reader = BufReader::new((&mut f).take(meta.len() - start));
        if start != 0 {
            reader.skip_until(b'\n').ok()?;
        }
        let mut step = None;
        for line in reader.split(b'\n').map_while(Result::ok) {
            if let Ok(item) = serde_json::from_slice::<Step>(&line)
                && item.r#type == "USER_INPUT"
            {
                step = Some(item.step_index)
            }
        }
        if step.is_some() || start == 0 {
            return step;
        }
        window *= 2;
    }
}
fn directory(home: &Path) -> PathBuf {
    home.join("Library/Application Support/Junimo/antigravity-events")
}
pub fn record(home: &Path, data: &[u8]) -> Option<()> {
    let stop: Stop = serde_json::from_slice(data).ok()?;
    let id = stop.conversation_id;
    if id.is_empty() || id.contains('/') || matches!(id.as_str(), "." | "..") {
        return None;
    }
    let brain = home.join(".gemini/antigravity/brain").join(&id);
    if let Some(dir) = stop.artifact_directory_path
        && !dir.is_empty()
        && dir
            .strip_prefix("~/")
            .map_or_else(|| PathBuf::from(&dir), |d| home.join(d))
            != brain
    {
        return None;
    }
    let dir = directory(home);
    let marker = dir.join(digest(id.as_bytes()));
    if !stop.fully_idle
        || stop.error.is_some_and(|e| !e.is_empty())
        || !matches!(
            stop.termination_reason.as_str(),
            "model_stop" | "NO_TOOL_CALL"
        )
    {
        let _ = fs::remove_file(marker);
        return None;
    }
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&dir)
        .ok()?;
    let f = tempfile::NamedTempFile::new_in(dir).ok()?;
    serde_json::to_writer(
        f.as_file(),
        &Marker {
            input_step: input_step(brain.join(".system_generated/logs/transcript.jsonl")),
        },
    )
    .ok()?;
    f.persist(marker).ok()?;
    Some(())
}
struct Task {
    id: String,
    key: String,
    title: String,
    status: String,
    background: bool,
    input: i64,
    updated: i64,
    step: i64,
}
impl Task {
    fn working(&self) -> bool {
        self.status == "CASCADE_RUN_STATUS_RUNNING" || self.background
    }
    fn idle(&self) -> bool {
        self.status == "CASCADE_RUN_STATUS_IDLE" && !self.background
    }
}
type Stamp = Option<(SystemTime, u64)>;
fn stamp(p: &Path) -> Stamp {
    let m = p.metadata().ok()?;
    Some((m.modified().ok()?, m.len()))
}
fn load(path: &Path, wal: bool) -> rusqlite::Result<Vec<Task>> {
    let db = if wal {
        crate::history::readonly(path)?
    } else {
        const ESCAPE: &percent_encoding::AsciiSet =
            &percent_encoding::CONTROLS.add(b'%').add(b'?').add(b'#');
        let encoded =
            percent_encoding::utf8_percent_encode(path.to_str().unwrap_or_default(), ESCAPE);
        Connection::open_with_flags(
            format!("file:{encoded}?immutable=1"),
            OpenFlags::SQLITE_OPEN_URI | OpenFlags::SQLITE_OPEN_READ_ONLY,
        )?
    };
    db.prepare("SELECT conversation_id,COALESCE(title,''),status,not_fully_idle,
      CAST((julianday(last_user_input_time)-2440587.5)*86400000 AS INTEGER),
      CAST(ROUND((julianday(last_modified_time)-2440587.5)*86400000) AS INTEGER),last_user_input_step_index
      FROM conversation_summaries WHERE nesting_depth=0 AND parent_conversation_id='' AND killed=0")?
      .query_map([],|row|{
          let name:String=row.get(0)?;
          let input=row.get::<_,Option<i64>>(4)?.unwrap_or_default();
          let step=row.get::<_,Option<i64>>(6)?.unwrap_or_default();
          let id=digest(&serde_json::to_vec(&(&name,input,step)).unwrap());
          Ok(Task{id,key:digest(name.as_bytes()),title:row.get(1)?,status:row.get(2)?,background:row.get(3)?,input,updated:row.get::<_,Option<i64>>(5)?.unwrap_or_default(),step})
      })?.collect()
}

#[derive(Default)]
pub struct Monitor {
    version: (Stamp, Stamp),
    tasks: Option<Vec<Task>>,
    idle: HashMap<String, SystemTime>,
    matched: HashMap<String, (SystemTime, String, SystemTime)>,
    snapshot: Snapshot,
}
fn millis(t: SystemTime) -> i64 {
    t.duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as i64
}
impl Monitor {
    pub fn refresh(
        &mut self,
        home: &Path,
        running: bool,
        started: SystemTime,
        now: SystemTime,
    ) -> Snapshot {
        let path = home.join(".gemini/antigravity/conversation_summaries.db");
        let wal = path.with_extension("db-wal");
        let version = (stamp(&path), stamp(&wal));
        if self.version != version || (self.tasks.is_none() && version.0.is_some()) {
            self.version = version;
            self.tasks = version
                .0
                .and_then(|_| load(&path, version.1.is_some()).ok())
                .filter(|_| version == (stamp(&path), stamp(&wal)));
            if let Some(rows) = &self.tasks {
                self.idle = rows
                    .iter()
                    .filter(|r| r.idle())
                    .map(|r| (r.id.clone(), self.idle.get(&r.id).copied().unwrap_or(now)))
                    .collect();
            }
        }
        let mut recent = HashMap::new();
        for entry in fs::read_dir(directory(home))
            .into_iter()
            .flatten()
            .flatten()
        {
            let key = entry.file_name().to_string_lossy().into_owned();
            if key.len() != 64
                || !key.bytes().all(|b| b.is_ascii_hexdigit())
                || !entry.file_type().is_ok_and(|t| t.is_file())
            {
                continue;
            }
            let Some((when, size)) = stamp(&entry.path()) else {
                continue;
            };
            let age = millis(now) - millis(when);
            if age > 86400000 {
                let _ = fs::remove_file(entry.path());
            } else if when >= started && when <= now && age < 30000 && size <= 256 {
                recent.insert(key, (entry.path(), when));
            }
        }
        self.matched
            .retain(|_, (_, _, t)| millis(now) - millis(*t) < 86400000);
        let s = &mut self.snapshot;
        s.is_app_running = Some(running);
        s.events.clear();
        let rows = self.tasks.as_deref().unwrap_or_default();
        let active = rows
            .iter()
            .filter(|r| r.working())
            .max_by_key(|r| r.updated);
        let working = if active.is_some() {
            Some(running)
        } else if self.tasks.is_some() && rows.iter().all(|r| r.idle()) {
            Some(false)
        } else {
            None
        };
        if s.is_working != working {
            let task = active.filter(|_| running);
            s.working_observation = Some(Observation {
                observed_at_millis: millis(now),
                input_at_millis: task.map(|r| r.input),
                summary_updated_at_millis: task.map(|r| r.updated),
            });
            s.is_working = working
        }
        for t in rows
            .iter()
            .filter(|t| t.idle() && t.input > 0 && !recent.is_empty())
        {
            let Some((path, when)) = recent.get(&t.key) else {
                continue;
            };
            if millis(*when) < t.input {
                continue;
            }
            let previous = self.matched.get(&t.key);
            if previous.is_none_or(|(at, _, _)| at != when) {
                let Ok(data) = fs::read(path) else { continue };
                if stamp(path).map(|(at, _)| at) != Some(*when) {
                    continue;
                }
                let marker = if data == [1] {
                    Marker { input_step: None }
                } else if let Ok(m) = serde_json::from_slice(&data) {
                    m
                } else {
                    continue;
                };
                let same = previous.filter(|(_, id, _)| id == &t.id);
                if let Some(step) = marker.input_step {
                    if step != t.step {
                        continue;
                    }
                } else if self.idle[&t.id] < *when && same.is_none() {
                    continue;
                }
                self.matched.insert(
                    t.key.clone(),
                    (*when, t.id.clone(), same.map_or(*when, |(_, _, at)| *at)),
                );
            }
            let (_, id, at) = &self.matched[&t.key];
            if id == &t.id && millis(now) - millis(*at) < 30000 {
                let stopped_at = millis(*at) / 1000;
                s.events.push(Event {
                    id: id.clone(),
                    title: t.title.clone(),
                    stopped_at,
                    notify_until: stopped_at + 30,
                })
            }
        }
        s.events
            .sort_by(|a, b| (a.stopped_at, &a.id).cmp(&(b.stopped_at, &b.id)));
        s.clone()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;
    // Stop 先到时必须等同轮摘要进入空闲，后台工作未结束和新一轮都不能沿用旧标记。
    #[test]
    fn matching_summary() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path();
        let app = home.join(".gemini/antigravity");
        let logs = app.join("brain/c/.system_generated/logs");
        fs::create_dir_all(&logs).unwrap();
        fs::write(
            logs.join("transcript.jsonl"),
            r#"{"type":"USER_INPUT","step_index":7}"#,
        )
        .unwrap();
        let db = Connection::open(app.join("conversation_summaries.db")).unwrap();
        db.execute_batch("CREATE TABLE conversation_summaries(conversation_id,title,status,not_fully_idle,killed,last_user_input_time,last_modified_time,last_user_input_step_index,nesting_depth,parent_conversation_id);
        INSERT INTO conversation_summaries VALUES('c','test','CASCADE_RUN_STATUS_IDLE',0,0,'2026-01-01','2026-01-02',6,0,'');").unwrap();
        let started = SystemTime::now() - Duration::from_secs(2);
        let mut m = Monitor::default();
        let stop = br#"{"conversationId":"c","fullyIdle":true,"terminationReason":"model_stop"}"#;
        record(home, stop).unwrap();
        let refresh = |m: &mut Monitor| m.refresh(home, true, started, SystemTime::now());
        assert!(refresh(&mut m).events.is_empty());
        db.execute_batch(
            "UPDATE conversation_summaries SET not_fully_idle=1,last_user_input_step_index=7",
        )
        .unwrap();
        let running = refresh(&mut m);
        assert_eq!(running.is_working, Some(true));
        assert!(running.events.is_empty());
        db.execute_batch("UPDATE conversation_summaries SET not_fully_idle=0")
            .unwrap();
        let finished = refresh(&mut m);
        assert_eq!(finished.is_working, Some(false));
        assert_eq!(finished.events.len(), 1);
        record(home, stop).unwrap();
        assert!(refresh(&mut m).events == finished.events);
        db.execute_batch("UPDATE conversation_summaries SET last_user_input_step_index=8")
            .unwrap();
        assert!(refresh(&mut m).events.is_empty());
    }
    // 桌面端正常结束生成标记，其他客户端不能覆写它，取消或失败会撤销标记。
    #[test]
    fn cancel() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path();
        let path = directory(home).join(digest(b"c"));
        record(
            home,
            br#"{"conversationId":"c","terminationReason":"NO_TOOL_CALL","fullyIdle":true}"#,
        )
        .unwrap();
        record(
            home,
            br#"{"conversationId":"c","artifactDirectoryPath":"/tmp/other","fullyIdle":false}"#,
        );
        assert!(path.is_file());
        record(home, br#"{"conversationId":"c","fullyIdle":false}"#);
        assert!(!path.exists())
    }
}
