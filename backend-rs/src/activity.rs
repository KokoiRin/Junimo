use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet, VecDeque};
use std::time::Duration;

const START_GRACE_MS: i64 = 8_000;
const FRESHNESS_SECONDS: i64 = 15;

#[derive(Deserialize, Serialize, Clone, Copy, Debug)]
pub enum Kind {
    UserPromptSubmit,
    Stop,
    Interrupt,
    PermissionRequest,
}
#[derive(Deserialize, Serialize, Debug)]
pub struct Hook {
    pub hook_event_name: Kind,
    pub session_id: String,
    pub turn_id: String,
}
impl Hook {
    pub fn valid(&self) -> bool {
        let id = |s: &str| {
            (1..=128).contains(&s.len())
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
        };
        id(&self.turn_id)
            && id(&self.session_id)
            && (!matches!(self.hook_event_name, Kind::PermissionRequest)
                || writer_id(&self.session_id))
    }
}
pub fn writer_id(s: &str) -> bool {
    s.len() == 36
        && s.bytes().enumerate().all(|(i, b)| {
            if matches!(i, 8 | 13 | 18 | 23) {
                b == b'-'
            } else {
                b.is_ascii_digit() || (b'a'..=b'f').contains(&b)
            }
        })
}
#[derive(Clone, Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Event {
    pub id: String,
    pub thread_id: String,
    pub title: String,
    pub completed_at: i64,
    pub notify_until: i64,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Snapshot {
    pub is_working: bool,
    pub approval_thread_id: Option<String>,
    pub status: &'static str,
    pub completion_event: Option<Event>,
}
impl Default for Snapshot {
    fn default() -> Self {
        Self {
            is_working: false,
            approval_thread_id: None,
            status: "loading",
            completion_event: None,
        }
    }
}
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Turn {
    pub id: String,
    pub status: String,
    pub completed_at: Option<i64>,
}
pub struct Thread {
    pub id: String,
    pub title: String,
    pub turns: Vec<Turn>,
}
impl Thread {
    fn candidate(&self, now: i64) -> Option<Event> {
        let first = self.turns.first()?;
        let at = first.completed_at?;
        if first.id.is_empty()
            || first.status != "completed"
            || at <= 0
            || at > now
            || now - at > FRESHNESS_SECONDS
            || self.turns.iter().any(|t| t.status == "inProgress")
        {
            return None;
        }
        Some(Event {
            id: first.id.clone(),
            thread_id: self.id.clone(),
            title: if self.title.trim().is_empty() {
                "Codex 任务".into()
            } else {
                self.title.trim().into()
            },
            completed_at: at,
            notify_until: at + FRESHNESS_SECONDS,
        })
    }
}

#[derive(Clone)]
pub struct Approval {
    pub turn: String,
    pub since: i64,
    concurrent: bool,
    visible: bool,
}
#[derive(Default)]
pub struct Activity {
    pub snapshot: Snapshot,
    starts: HashMap<String, (String, i64)>,
    stops: HashMap<String, (String, i64)>,
    pub approvals: HashMap<String, Approval>,
    seen: HashMap<String, i64>,
    pending: VecDeque<Event>,
    baseline: Option<i64>,
    hooks: bool,
    check_until: i64,
}
impl Activity {
    pub fn active_starts(&self, ms: i64) -> impl Iterator<Item = &str> {
        self.starts
            .iter()
            .filter(move |(_, (_, until))| *until > ms)
            .map(|(id, _)| id.as_str())
    }
    pub fn hook(&mut self, h: Hook, ms: i64) {
        let Hook {
            hook_event_name: kind,
            session_id: thread,
            turn_id: id,
        } = h;
        let done = self.seen.contains_key(&id) || self.stops.contains_key(&id);
        if matches!(kind, Kind::PermissionRequest) {
            if !done {
                let mut request = Approval {
                    turn: id,
                    since: ms,
                    concurrent: false,
                    visible: false,
                };
                for (key, other) in &mut self.approvals {
                    if key != &thread {
                        other.concurrent = true;
                        request.concurrent = true
                    }
                }
                self.approvals.insert(thread, request);
            }
            return;
        }
        self.hooks = true;
        if self
            .approvals
            .get(&thread)
            .is_some_and(|a| (a.turn != id) == matches!(kind, Kind::UserPromptSubmit))
        {
            self.approvals.remove(&thread);
        }
        match kind {
            Kind::UserPromptSubmit if !done => {
                self.pending.retain(|e| e.thread_id != thread || e.id == id);
                self.starts.insert(thread, (id, ms + START_GRACE_MS));
                self.snapshot.is_working = true;
            }
            Kind::Stop | Kind::Interrupt => {
                if self.starts.get(&thread).is_some_and(|(t, _)| t == &id) {
                    self.starts.remove(&thread);
                }
                if matches!(kind, Kind::Interrupt) {
                    self.stops.remove(&id);
                    self.pending.retain(|e| e.id != id);
                    self.seen.insert(id, ms / 1000);
                    self.check_until = ms + 1000;
                } else if !done {
                    self.stops.insert(id, (thread, ms + 4000));
                }
            }
            _ => (),
        }
        self.publish_approval()
    }
    pub fn targets(&self) -> HashSet<String> {
        self.starts
            .keys()
            .chain(self.stops.values().map(|(thread, _)| thread))
            .chain(self.pending.iter().map(|e| &e.thread_id))
            .cloned()
            .collect()
    }
    pub fn interval(&self, ms: i64) -> Duration {
        Duration::from_millis(
            if !self.stops.is_empty() || !self.pending.is_empty() || ms < self.check_until {
                350
            } else if !self.approvals.is_empty() {
                1000
            } else if self.snapshot.is_working {
                // Stop 丢失或先于数据库落盘时，尽快复核，空闲时仍然低频扫描。
                2000
            } else if self.hooks && self.snapshot.status == "available" {
                8000
            } else {
                3000
            },
        )
    }
    fn publish_approval(&mut self) {
        self.snapshot.approval_thread_id = self
            .approvals
            .iter()
            .filter(|(_, r)| r.visible)
            .min_by_key(|(id, r)| (r.since, *id))
            .map(|(id, _)| id.clone())
    }
    pub fn check_approvals(&mut self, waiting: &HashSet<String>, last_reply: i64, ms: i64) {
        self.approvals.retain(|thread, r| {
            if ms < r.since + 1000 {
                return true;
            }
            r.visible = (r.concurrent || last_reply < r.since) && waiting.contains(thread);
            r.visible
        });
        self.publish_approval()
    }
    // Stop 只能请求核对。持久化成功且没有新一轮覆盖时才发布，每次至多交付一个。
    pub fn scan(&mut self, threads: Option<&[Thread]>, working: bool, ms: i64) {
        let now = ms / 1000;
        self.stops.retain(|_, (_, until)| *until > ms);
        self.snapshot.is_working = working || self.starts.values().any(|(_, until)| ms < *until);
        self.seen.retain(|_, at| *at >= now - FRESHNESS_SECONDS);
        let Some(threads) = threads else {
            // 暂时失败时保留一次补查机会，超过通知有效期就不再为旧轮次高频重试。
            self.pending.retain(|event| event.notify_until >= now);
            self.starts
                .retain(|_, (_, until)| ms < *until + FRESHNESS_SECONDS * 1000);
            self.snapshot.status = "unavailable";
            return;
        };
        let first = self.baseline.is_none();
        let baseline = *self.baseline.get_or_insert(now);
        let mut current: Vec<_> = threads
            .iter()
            .filter_map(|t| t.candidate(now))
            .filter(|e| {
                self.starts.get(&e.thread_id).is_none_or(|(id, until)| {
                    // 保护期内只认对应轮次。恢复采集后可交付更新的结果，仍拦截开始前的旧成功。
                    *id == e.id
                        || (ms >= *until && e.completed_at > (*until - START_GRACE_MS) / 1000)
                })
            })
            .collect();
        current.sort_by(|a, b| (a.completed_at, &a.id).cmp(&(b.completed_at, &b.id)));
        self.pending.retain(|e| {
            current
                .iter()
                .any(|c| c.id == e.id && c.thread_id == e.thread_id)
        });
        for event in current {
            if self
                .approvals
                .get(&event.thread_id)
                .is_some_and(|r| r.turn == event.id)
            {
                self.approvals.remove(&event.thread_id);
            }
            let observed = self
                .stops
                .get(&event.id)
                .is_some_and(|(s, _)| s == &event.thread_id);
            if (observed || (!first && event.completed_at >= baseline))
                && !self.seen.contains_key(&event.id)
            {
                self.stops.remove(&event.id);
                self.pending.push_back(event);
            }
        }
        for t in threads.iter().flat_map(|t| &t.turns) {
            if t.status == "completed"
                && let Some(at) = t.completed_at
                && (now - FRESHNESS_SECONDS..=now).contains(&at)
            {
                self.seen.insert(t.id.clone(), at);
            }
        }
        self.starts
            .retain(|_, (id, until)| ms < *until && !self.seen.contains_key(id));
        self.snapshot.is_working = working || !self.starts.is_empty();
        self.publish_approval();
        self.snapshot.status = "available";
        if let Some(event) = self.pending.pop_front() {
            self.snapshot.completion_event = Some(event)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use Kind::*;
    fn hook(kind: Kind, thread: &str, id: &str) -> Hook {
        Hook {
            session_id: thread.into(),
            turn_id: id.into(),
            hook_event_name: kind,
        }
    }
    fn row(thread: &str, id: &str, status: &str, at: i64) -> Thread {
        Thread {
            id: thread.into(),
            title: String::new(),
            turns: vec![Turn {
                id: id.into(),
                status: status.into(),
                completed_at: Some(at),
            }],
        }
    }
    fn model() -> Activity {
        let mut m = Activity::default();
        m.scan(Some(&[]), false, 100000);
        m
    }

    // 首次启动、重读历史和重复 Stop 都不重播旧成功，启动期间刚收到的 Stop 可以交付一次。
    #[test]
    fn startup() {
        for observed in [false, true] {
            let mut m = Activity::default();
            if observed {
                m.hook(hook(Stop, "a", "1"), 100000)
            }
            let rows = [row("a", "1", "completed", 99)];
            m.scan(Some(&rows), false, 100000);
            let expected = m.snapshot.clone();
            assert_eq!(expected.completion_event.is_some(), observed);
            m.hook(hook(Stop, "a", "1"), 100100);
            m.scan(Some(&rows), false, 101000);
            assert_eq!(m.snapshot, expected);
            assert!(m.pending.is_empty());
        }
    }
    // 工作中漏掉结束回调时应每两秒复核，最后一个写入者结束后恢复八秒空闲间隔。
    #[test]
    fn recheck_active_without_stop() {
        let mut m = model();
        m.hook(hook(UserPromptSubmit, "a", "1"), 100000);
        m.scan(Some(&[]), true, 110000);
        assert!(m.snapshot.is_working);
        assert_eq!(m.interval(110000), Duration::from_secs(2));
        m.scan(Some(&[]), false, 112000);
        assert!(!m.snapshot.is_working);
        assert_eq!(m.interval(112000), Duration::from_secs(8));
    }
    // Stop 早于落盘时保持静默，真实成功后即使漏掉下一次 Stop 也能发现新完成。
    #[test]
    fn stop_before_commit() {
        let mut m = model();
        m.hook(hook(UserPromptSubmit, "a", "1"), 100000);
        assert!(m.snapshot.is_working);
        m.hook(hook(Stop, "a", "1"), 101000);
        m.scan(Some(&[row("a", "1", "inProgress", 101)]), true, 101000);
        assert!(m.snapshot.completion_event.is_none());
        assert_eq!(m.interval(101000), Duration::from_millis(350));
        m.scan(Some(&[row("a", "1", "completed", 101)]), false, 102000);
        let event = m.snapshot.completion_event.as_ref().unwrap();
        assert_eq!(
            (&*event.id, event.notify_until, &*event.title),
            ("1", 116, "Codex 任务")
        );
        assert_eq!(m.interval(102000), Duration::from_secs(8));
        m.scan(Some(&[row("a", "2", "completed", 103)]), false, 110000);
        assert_eq!(m.snapshot.completion_event.unwrap().id, "2");
    }
    // 中断、失败、超时、未来时间以及仍有旧轮运行的会话都不能产生提示。
    #[test]
    fn suppress_invalid() {
        let mut m = model();
        m.hook(hook(Interrupt, "a", "1"), 101000);
        let mut busy = row("b", "2", "completed", 118);
        busy.turns.push(Turn {
            id: "old".into(),
            status: "inProgress".into(),
            completed_at: None,
        });
        m.scan(Some(&[row("a", "1", "completed", 101)]), false, 101000);
        assert!(m.snapshot.completion_event.is_none());
        m.scan(
            Some(&[
                busy,
                row("c", "3", "failed", 119),
                row("d", "4", "completed", 101),
                row("e", "5", "completed", 121),
            ]),
            false,
            120000,
        );
        assert!(m.snapshot.completion_event.is_none())
    }
    // 历史查询持续失败时，过期的排队提醒和开始信号应退出补查，不再每 350 毫秒重试。
    #[test]
    fn unavailable_expires_pending_work() {
        let mut m = model();
        m.scan(
            Some(&[
                row("a", "1", "completed", 101),
                row("b", "2", "completed", 101),
            ]),
            false,
            101000,
        );
        m.hook(hook(UserPromptSubmit, "c", "3"), 102000);
        m.scan(None, false, 110500);
        assert_eq!(m.targets(), HashSet::from(["b".into(), "c".into()]));
        assert_eq!(m.interval(110500), Duration::from_millis(350));
        m.scan(None, false, 126000);
        assert!(m.targets().is_empty());
        assert_eq!(m.interval(126000), Duration::from_secs(3));
        assert!(!m.snapshot.is_working);
    }

    // 会话开始后漏掉 Stop，历史查询恢复时仍应提醒同一会话中已经完成的新一轮。
    #[test]
    fn expired_start_cannot_hide_later_completion() {
        let mut m = model();
        m.hook(hook(UserPromptSubmit, "a", "1"), 100000);
        m.scan(None, false, 110000);
        m.scan(Some(&[row("a", "2", "completed", 114)]), false, 115000);
        assert_eq!(m.snapshot.completion_event.unwrap().id, "2");
    }

    // 历史查询恢复时若只看到本次输入之前的成功，即使保护期已过也不能误报完成。
    #[test]
    fn recovery_keeps_superseded_success_silent() {
        let mut m = model();
        m.hook(hook(UserPromptSubmit, "a", "2"), 103000);
        m.scan(None, false, 110000);
        m.scan(Some(&[row("a", "1", "completed", 102)]), false, 114000);
        assert!(m.snapshot.completion_event.is_none());
    }

    // 同时完成时按时间和轮次排序，第二个会话若已开始新一轮就撤销排队的旧提醒。
    #[test]
    fn queued() {
        for replaced in [true, false] {
            let mut m = model();
            let rows = [
                row("b", "2", "completed", 101),
                row("a", "1", "completed", 101),
            ];
            m.scan(Some(&rows), false, 101000);
            assert_eq!(m.snapshot.completion_event.as_ref().unwrap().id, "1");
            if replaced {
                m.hook(hook(UserPromptSubmit, "b", "new"), 101100)
            }
            m.scan(Some(&rows), false, 101500);
            assert_eq!(
                m.snapshot.completion_event.unwrap().id,
                if replaced { "1" } else { "2" }
            );
        }
    }
    // 一秒内答复不亮灯，并发时全局答复不能误清其他会话，最早等待者结束后切到下一个。
    #[test]
    fn approvals() {
        let mut m = model();
        let waiting = HashSet::from(["a".into(), "b".into()]);
        m.hook(hook(PermissionRequest, "a", "1"), 100000);
        m.check_approvals(&waiting, 0, 100999);
        assert_eq!(m.snapshot.approval_thread_id, None);
        m.check_approvals(&waiting, 100999, 101000);
        assert_eq!(m.snapshot.approval_thread_id, None);
        m.hook(hook(PermissionRequest, "a", "1"), 102000);
        m.hook(hook(PermissionRequest, "b", "2"), 102200);
        m.check_approvals(&waiting, 102500, 104000);
        assert_eq!(m.snapshot.approval_thread_id.as_deref(), Some("a"));
        m.hook(hook(Stop, "a", "1"), 104010);
        assert_eq!(m.snapshot.approval_thread_id.as_deref(), Some("b"));
        m.hook(hook(Interrupt, "b", "2"), 104020);
        assert_eq!(m.snapshot.approval_thread_id, None);
    }
    // 回调不能携带路径或不合法的授权会话，转发数据只保留三个路由字段。
    #[test]
    fn hook_validation() {
        assert!(!hook(Stop, "../a", "b").valid());
        assert!(!hook(PermissionRequest, "a", "b").valid());
        let event: Hook = serde_json::from_str(
            r#"{"hook_event_name":"Stop","turn_id":"1","session_id":"2","prompt":"secret"}"#,
        )
        .unwrap();
        assert_eq!(
            serde_json::to_value(event)
                .unwrap()
                .as_object()
                .unwrap()
                .len(),
            3
        );
    }
}
