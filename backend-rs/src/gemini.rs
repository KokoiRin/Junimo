use crate::quota::Quota;
use http_body_util::{BodyExt, Full, Limited};
use hyper::{Request, body::Bytes};
use serde::Deserialize;
use serde_json::Value;
use std::{
    fs,
    io::Read,
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::Path,
};
use time::{OffsetDateTime, format_description::well_known::Rfc3339};
use tokio::{net::TcpStream, process::Command};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Hub {
    pid: i32,
    http_port: u16,
    csrf_token: String,
}

async fn registered(path: &Path) -> Option<Hub> {
    let file = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .ok()?;
    let meta = file.metadata().ok()?;
    if !meta.is_file()
        || meta.mode() & 0o077 != 0
        || meta.uid() != unsafe { libc::getuid() }
        || meta.len() > 8192
    {
        return None;
    }
    let hub: Hub = serde_json::from_reader(file.take(8192)).ok()?;
    if hub.pid <= 0 || hub.http_port == 0 || hub.csrf_token.is_empty() {
        return None;
    }
    let output = Command::new("/bin/ps")
        .args(["-p", &hub.pid.to_string(), "-o", "comm="])
        .kill_on_drop(true)
        .output()
        .await
        .ok()?;
    (output.status.success()
        && String::from_utf8_lossy(&output.stdout)
            .trim()
            .ends_with("/Antigravity.app/Contents/Resources/bin/language_server"))
    .then_some(hub)
}
pub async fn query(home: &Path) -> Option<Quota> {
    let mut active = None;
    for entry in fs::read_dir(home.join(".gemini/antigravity/daemon"))
        .ok()?
        .flatten()
    {
        let name = entry.file_name();
        let s = name.to_string_lossy();
        if s.starts_with("hub_")
            && s.ends_with(".json")
            && let Some(hub) = registered(&entry.path()).await
        {
            if active.is_some() {
                return None;
            }
            active = Some(hub)
        }
    }
    let hub = active?;
    let socket = TcpStream::connect((std::net::Ipv4Addr::LOCALHOST, hub.http_port))
        .await
        .ok()?;
    // 校验本次 TCP 连接对端，再使用同一连接发送本机请求。禁止重定向。
    let peer = socket.peer_addr().ok()?;
    let expect = format!("n{peer}->{}", socket.local_addr().ok()?);
    let out = Command::new("/usr/sbin/lsof")
        .args([
            "-nP",
            "-a",
            "-p",
            &hub.pid.to_string(),
            &format!("-iTCP:{}", hub.http_port),
            "-sTCP:ESTABLISHED",
            "-Fn",
        ])
        .kill_on_drop(true)
        .output()
        .await
        .ok()?;
    if !out.status.success()
        || !String::from_utf8_lossy(&out.stdout)
            .lines()
            .any(|line| line == expect)
    {
        return None;
    }
    let req =
        Request::post("/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary")
            .header("host", peer.to_string())
            .header("content-type", "application/json")
            .header("connect-protocol-version", "1")
            .header("x-codeium-csrf-token", hub.csrf_token)
            .header("connection", "close")
            .body(Full::new(Bytes::from_static(b"{}")))
            .ok()?;
    let (mut tx, conn) =
        hyper::client::conn::http1::handshake(hyper_util::rt::TokioIo::new(socket))
            .await
            .ok()?;
    tokio::spawn(async move {
        let _ = tokio::time::timeout(std::time::Duration::from_secs(8), conn).await;
    });
    let resp = tx.send_request(req).await.ok()?;
    if resp.status() != 200 {
        return None;
    }
    let bytes = Limited::new(resp.into_body(), 1 << 20)
        .collect()
        .await
        .ok()?
        .to_bytes();
    parse(
        &serde_json::from_slice(&bytes).ok()?,
        crate::now_ms() / 1000,
    )
}
fn parse(payload: &Value, now: i64) -> Option<Quota> {
    for group in payload["response"]["groups"].as_array()? {
        if !group["displayName"]
            .as_str()
            .is_some_and(|n| n.eq_ignore_ascii_case("Gemini Models"))
        {
            continue;
        }
        for b in group["buckets"].as_array()? {
            if b["bucketId"] == "gemini-weekly"
                && b["window"] == "weekly"
                && let Some(percent) = b["remainingFraction"].as_f64()
                && (0.0..=1.0).contains(&percent)
                && let Some(ts) = b["resetTime"].as_str()
                && let Ok(reset) = OffsetDateTime::parse(ts, &Rfc3339)
                && reset.unix_timestamp() > now
            {
                return Some(Quota::weekly(
                    (percent * 100.).round() as i64,
                    reset.unix_timestamp(),
                    now,
                    "",
                ));
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    // Gemini 只读有效周桶，零额度有效，过期或越界的读数无效。
    #[test]
    fn weekly() {
        for (fraction, now, want) in [
            (0., 100, Some(0)),
            (0.956, 100, Some(96)),
            (1.1, 100, None),
            (0.5, 200, None),
        ] {
            let data = json!({"response":{"groups":[{"displayName":"Gemini Models","buckets":[{"bucketId":"gemini-5h"},{"bucketId":"gemini-weekly","window":"weekly","remainingFraction":fraction,"resetTime":"1970-01-01T00:03:20Z"}]}]}});
            assert_eq!(
                serde_json::to_value(parse(&data, now)).unwrap()["primary"]["remainingPercent"]
                    .as_i64(),
                want
            )
        }
    }
}
