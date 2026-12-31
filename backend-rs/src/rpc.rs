//! 每个会话只允许一个在途请求。超时丢弃整个连接，迟到的答复不能串到下一轮。
use crate::activity::{Thread, Turn};
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    path::{Path, PathBuf},
    process::Stdio,
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    process::{Child, ChildStdin, ChildStdout, Command},
};

pub fn client_info() -> Value {
    json!({
        "clientInfo":{"name":"junimo","title":"Junimo","version":"0.2.0"},
        "capabilities":{"experimentalApi":true}
    })
}

fn executable(home: &Path) -> Option<PathBuf> {
    let mut paths: Vec<PathBuf> = std::env::var_os("JUNIMO_CODEX_EXECUTABLE")
        .map(PathBuf::from)
        .into_iter()
        .collect();
    if let Some(path) = std::env::var_os("PATH") {
        paths.extend(std::env::split_paths(&path).map(|d| d.join("codex")))
    }
    for path in [
        ".local/bin/codex",
        ".cargo/bin/codex",
        ".npm-global/bin/codex",
        "Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
        "Applications/ChatGPT.app/Contents/Resources/codex",
        "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
        "/Applications/ChatGPT.app/Contents/Resources/codex",
        "/opt/homebrew/bin/codex",
        "/usr/local/bin/codex",
    ] {
        paths.push(home.join(path))
    }
    use std::os::unix::fs::PermissionsExt;
    paths.into_iter().find(|p| {
        p.metadata()
            .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
    })
}
pub struct Session {
    child: Child,
    reader: BufReader<ChildStdout>,
    writer: ChildStdin,
    id: u64,
}
impl Session {
    async fn start(exe: &Path) -> Option<Self> {
        let mut child = Command::new(exe)
            .args(["app-server", "--stdio"])
            .kill_on_drop(true)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .ok()?;
        let mut s = Self {
            reader: BufReader::new(child.stdout.take()?),
            writer: child.stdin.take()?,
            child,
            id: 0,
        };
        s.call("initialize", client_info()).await?;
        s.send(json!({"method":"initialized"})).await?;
        Some(s)
    }
    async fn send(&mut self, v: Value) -> Option<()> {
        let mut bytes = serde_json::to_vec(&v).ok()?;
        bytes.push(b'\n');
        self.writer.write_all(&bytes).await.ok()
    }
    async fn call(&mut self, method: &str, params: Value) -> Option<Value> {
        self.id += 1;
        self.send(json!({"id":self.id,"method":method,"params":params}))
            .await?;
        let mut buffer = vec![];
        loop {
            buffer.clear();
            (&mut self.reader)
                .take(32 << 20)
                .read_until(b'\n', &mut buffer)
                .await
                .ok()?;
            let mut v: Value = serde_json::from_slice(&buffer).ok()?;
            if v["id"] == self.id {
                return v.get_mut("result").map(Value::take);
            }
        }
    }
    pub async fn read_quota(home: &Path) -> Option<Value> {
        Self::read_once(&executable(home)?).await
    }

    async fn read_once(exe: &Path) -> Option<Value> {
        let mut rpc = Self::start(exe).await?;
        let value = rpc.call("account/rateLimits/read", Value::Null).await;
        rpc.close().await;
        value
    }

    async fn close(mut self) {
        // 正常路径让 app-server 从 stdin 收到 EOF，异常或取消时由 kill_on_drop 兜底。
        drop(self.writer);
        if tokio::time::timeout(Duration::from_millis(500), self.child.wait())
            .await
            .is_err()
        {
            let _ = self.child.kill().await;
        }
    }

    pub async fn fallback(home: &Path, targets: &HashSet<String>) -> Option<Vec<Thread>> {
        tokio::time::timeout(Duration::from_secs(15), async {
            let mut rpc = Self::start(&executable(home)?).await?;
            let list = rpc
                .call(
                    "thread/list",
                    json!({"limit":12,"sortKey":"updated_at","sortDirection":"desc"}),
                )
                .await?;
            let mut ids = targets.clone();
            let mut result = vec![];
            for row in list["data"].as_array()? {
                let id = row["id"].as_str()?;
                ids.remove(id);
                let title = row["name"]
                    .as_str()
                    .filter(|s| !s.trim().is_empty())
                    .or(row["preview"].as_str())
                    .unwrap_or_default();
                result.push(Thread {
                    id: id.into(),
                    title: title.into(),
                    turns: rpc.turns(id).await?,
                });
            }
            for id in ids {
                if let Some(turns) = rpc.turns(&id).await {
                    result.push(Thread {
                        id,
                        title: String::new(),
                        turns,
                    })
                }
            }
            rpc.close().await;
            Some(result)
        })
        .await
        .ok()
        .flatten()
    }
    async fn turns(&mut self, id: &str) -> Option<Vec<Turn>> {
        let mut response = self
            .call(
                "thread/turns/list",
                json!({"threadId":id,"limit":20,"itemsView":"notLoaded","sortDirection":"desc"}),
            )
            .await?;
        serde_json::from_value(response["data"].take()).ok()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, os::unix::fs::PermissionsExt};

    // 兼容模式只在查询期间启动子进程，得到额度后关闭输入并等待它退出，连续两次读取均不遗留进程。
    #[tokio::test]
    async fn child_exits_after_query() {
        let tmp = tempfile::tempdir().unwrap();
        let exe = tmp.path().join("codex");
        fs::write(
            &exe,
            r#"#!/bin/sh
read -r init
echo '{"id":1,"result":{}}'
read -r ready
read -r quota
echo '{"id":2,"result":{"rateLimits":{"limitId":"codex"}}}'
if ! read -r end; then echo "$$" >> "$0.exited"; fi
"#,
        )
        .unwrap();
        fs::set_permissions(&exe, fs::Permissions::from_mode(0o700)).unwrap();
        for n in 1..=2 {
            let response = tokio::time::timeout(Duration::from_secs(3), Session::read_once(&exe))
                .await
                .unwrap()
                .unwrap();
            assert_eq!(response["rateLimits"]["limitId"], "codex");
            let exited = fs::read_to_string(exe.with_extension("exited")).unwrap();
            assert_eq!(exited.lines().count(), n);
            let pid: i32 = exited.lines().last().unwrap().parse().unwrap();
            assert_eq!(unsafe { libc::kill(pid, 0) }, -1)
        }
    }
}
