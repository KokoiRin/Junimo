//! Work 路由和授权答复只影响工作态，不产生完成通知。
use std::{
    collections::HashMap,
    fs,
    io::{BufRead, BufReader, Read, Seek, SeekFrom},
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
};
use time::{OffsetDateTime, format_description::well_known::Rfc3339};
#[derive(Default)]
struct Route {
    stamp: i64,
    active: bool,
    window: String,
    browser: String,
    chat: String,
    thread: String,
}
#[derive(Default)]
pub struct Work {
    owner: String,
    offsets: HashMap<PathBuf, u64>,
    routes: HashMap<String, Route>,
    pub reply: i64,
}
fn field<'a>(s: &'a str, key: &str) -> &'a str {
    s.split_ascii_whitespace()
        .find_map(|x| x.strip_prefix(key)?.strip_prefix('='))
        .unwrap_or_default()
}
impl Work {
    pub fn active_ids(&self) -> impl Iterator<Item = &str> {
        self.routes
            .iter()
            .filter(|(_, route)| route.active)
            .map(|(id, _)| id.as_str())
    }
    fn route(&mut self, id: &str, w: &str, at: i64) -> Option<&mut Route> {
        self.routes
            .iter_mut()
            .find(|(k, r)| {
                !id.is_empty()
                    && (*k == id || r.browser == id)
                    && r.active
                    && r.stamp <= at
                    && (w.is_empty() || r.window.is_empty() || r.window == w)
            })
            .map(|(_, r)| r)
    }
    fn observe(&mut self, msg: &str, at: i64) {
        let f = |key| field(msg, key);
        let id = f("conversationId");
        let window = f("windowId");
        if msg.starts_with("[host-app-server-manager] Sending server response ") {
            if let Some((meta, _)) = msg.split_once(" response=")
                && !field(meta, "id").is_empty()
                && matches!(
                    field(meta, "method"),
                    "item/commandExecution/requestApproval"
                        | "item/fileChange/requestApproval"
                        | "item/permissions/requestApproval"
                )
            {
                self.reply = self.reply.max(at)
            }
            return;
        }
        if let Some(s) = msg.strip_prefix("[electron-message-handler] ") {
            if s.starts_with("IAB_LIFECYCLE received browser sidebar owner sync ") {
                if let Some(chat) = f("ownerRoutePath").strip_prefix("/c/")
                    && !chat.is_empty()
                    && !chat.contains(['%', ':', '/', '?', '#'])
                    && let Some(r) = self.route(id, window, at)
                    && r.chat.is_empty()
                {
                    r.chat = chat.into();
                    r.stamp = at
                }
            } else if s.starts_with("[desktop-notifications] received turn-complete ") {
                self.finish(at, |r| !id.is_empty() && r.thread == id)
            } else if s.starts_with("chatgpt_conversation_refetch_completed ")
                && f("currentNodeApplied") == "true"
                && f("statusAfter") == "idle"
            {
                self.finish(at, |r| !id.is_empty() && r.chat == id)
            }
            return;
        }
        let Some(s) = msg.strip_prefix("[browser-session-registry] IAB_LIFECYCLE ") else {
            return;
        };
        if s.starts_with("removed browser session window ") {
            self.finish(at, |r| !window.is_empty() && r.window == window)
        } else if s.starts_with("reassigned browser use route ") {
            let target = f("targetConversationId");
            let w = f("targetWindowId");
            if !target.is_empty()
                && !w.is_empty()
                && let Some(r) = self.route(f("sourceConversationId"), f("sourceWindowId"), at)
            {
                r.browser = target.into();
                r.window = w.into();
                r.stamp = at
            }
        } else if s.starts_with("bound local Work Codex session route ") {
            if !id.is_empty()
                && let Some(r) = self.route(f("browserConversationId"), window, at)
            {
                r.thread = id.into();
                r.stamp = at
            }
        } else if let Some((action, _)) = s.split_once(" local Work session route ")
            && matches!(action, "prepared" | "canceled")
            && id.starts_with("local-chatgpt:")
            && id != "local-chatgpt:"
            && self.routes.get(id).is_none_or(|r| r.stamp <= at)
        {
            self.routes.insert(
                id.into(),
                Route {
                    active: action == "prepared",
                    stamp: at,
                    window: window.into(),
                    ..Route::default()
                },
            );
        }
    }
    fn finish(&mut self, at: i64, matching: impl Fn(&Route) -> bool) {
        for r in self
            .routes
            .values_mut()
            .filter(|r| r.active && r.stamp <= at && matching(r))
        {
            r.active = false;
            r.stamp = at
        }
    }
    pub fn refresh(&mut self, home: &Path, ms: i64) -> bool {
        let lock = home.join("Library/Application Support/Codex/SingletonLock");
        let owner = fs::read_link(&lock)
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned();
        let Some(pid) = owner
            .rsplit_once('-')
            .and_then(|(_, p)| p.parse::<i32>().ok())
            .filter(|p| *p > 0 && unsafe { libc::kill(*p, 0) } == 0)
        else {
            *self = Self::default();
            return false;
        };
        if self.owner != owner {
            *self = Self {
                owner,
                ..Self::default()
            }
        }
        let today = ms / 86400000 * 86400000;
        let first = fs::symlink_metadata(lock)
            .map(|m| m.mtime() * 1000 + m.mtime_nsec() / 1000000)
            .unwrap_or(ms)
            .max(today - 86400000);
        self.routes.retain(|_, r| r.stamp >= first);
        let mut offsets = HashMap::new();
        for stamp in [today - 86400000, today] {
            let Ok(day) = OffsetDateTime::from_unix_timestamp(stamp / 1000) else {
                continue;
            };
            let dir = home.join(format!(
                "Library/Logs/com.openai.codex/{}/{:02}/{:02}",
                day.year(),
                day.month() as u8,
                day.day()
            ));
            let mut paths: Vec<_> = fs::read_dir(dir)
                .into_iter()
                .flatten()
                .flatten()
                .filter(|e| {
                    let name = e.file_name();
                    let s = name.to_string_lossy();
                    s.starts_with("codex-desktop-")
                        && s.contains(&format!("-{pid}-t0-"))
                        && s.ends_with(".log")
                })
                .map(|e| e.path())
                .collect();
            paths.sort();
            for path in paths {
                let offset = self.offsets.get(&path).copied().unwrap_or_default();
                offsets.insert(
                    path.clone(),
                    self.read(&path, offset, first).unwrap_or(offset),
                );
            }
        }
        self.offsets = offsets;
        self.routes.values().any(|r| r.active)
    }
    fn read(&mut self, path: &Path, mut pos: u64, first: i64) -> std::io::Result<u64> {
        let meta = fs::metadata(path)?;
        if meta.len() == pos || meta.mtime() * 1000 + 999 < first {
            return Ok(pos);
        }
        if meta.len() < pos {
            pos = 0
        }
        let mut file = fs::File::open(path)?;
        file.seek(SeekFrom::Start(pos))?;
        let mut reader = BufReader::new(file.take(meta.len() - pos));
        let mut line = Vec::new();
        loop {
            line.clear();
            let n = (&mut reader).take(4097).read_until(b'\n', &mut line)?;
            if n == 0 {
                break;
            }
            if !line.ends_with(b"\n") {
                if n == 4097 {
                    let rest = reader.skip_until(b'\n')?;
                    if rest > 0 {
                        pos += (n + rest) as u64;
                        continue;
                    }
                }
                break;
            }
            pos += n as u64;
            let Ok(text) = std::str::from_utf8(&line) else {
                continue;
            };
            if let Some((ts, msg)) = text.split_once(" info ")
                && (msg.starts_with("[browser-session-registry]")
                    || msg.starts_with("[electron-message-handler]")
                    || msg.starts_with("[host-app-server-manager] Sending server response "))
                && let Ok(time) = OffsetDateTime::parse(ts, &Rfc3339)
            {
                let at = (time.unix_timestamp_nanos() / 1000000) as i64;
                if at >= first {
                    self.observe(msg, at)
                }
            }
        }
        Ok(pos)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    // 浏览器重新分配标识后，执行线程完成、对话回到空闲、窗口关闭和原会话取消都能熄灭圆环。
    #[test]
    fn reassignment() {
        let registry = "[browser-session-registry] IAB_LIFECYCLE";
        let handler = "[electron-message-handler]";
        for end in [
            format!(
                "{handler} [desktop-notifications] received turn-complete conversationId=thread"
            ),
            format!(
                "{handler} chatgpt_conversation_refetch_completed conversationId=chat currentNodeApplied=true statusAfter=idle"
            ),
            format!("{registry} removed browser session window windowId=2"),
            format!("{registry} canceled local Work session route conversationId=local-chatgpt:1"),
        ] {
            let mut w = Work::default();
            w.observe(&format!("{registry} prepared local Work session route conversationId=local-chatgpt:1 windowId=1"),1);
            w.observe(&format!("{registry} reassigned browser use route sourceConversationId=local-chatgpt:1 sourceWindowId=1 targetConversationId=new targetWindowId=2"),2);
            w.observe(&format!("{registry} bound local Work Codex session route browserConversationId=new windowId=2 conversationId=thread"),3);
            w.observe(&format!("{handler} IAB_LIFECYCLE received browser sidebar owner sync windowId=2 conversationId=new ownerRoutePath=/c/chat"),4);
            w.observe(
                &format!("{registry} removed browser session window windowId=1"),
                5,
            );
            assert!(w.routes["local-chatgpt:1"].active);
            w.observe(&end, 6);
            assert!(!w.routes["local-chatgpt:1"].active)
        }
    }
    // 日志只写了一半时不消费本行，追加完成后才能识别授权答复。
    #[test]
    fn partial() {
        let file = tempfile::NamedTempFile::new().unwrap();
        let text = "2026-12-01T01:02:03Z info [host-app-server-manager] Sending server response id=1 method=item/fileChange/requestApproval response={}";
        fs::write(file.path(), text).unwrap();
        let mut w = Work::default();
        assert_eq!(w.read(file.path(), 0, 0).unwrap(), 0);
        assert_eq!(w.reply, 0);
        fs::write(file.path(), format!("{text}\n")).unwrap();
        assert!(w.read(file.path(), 0, 0).unwrap() > 0);
        assert!(w.reply > 0)
    }
}
