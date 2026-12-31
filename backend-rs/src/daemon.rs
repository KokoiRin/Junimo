//! 只连接 Codex 已经运行的本机服务。一次刷新一个短连接，不负责启动或停止服务。
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::{FileTypeExt, MetadataExt},
    path::Path,
};
use tokio::net::UnixStream;
use tokio_tungstenite::{
    WebSocketStream, client_async_with_config,
    tungstenite::{Message, protocol::WebSocketConfig},
};

type Socket = WebSocketStream<UnixStream>;

async fn connect(root: &Path) -> Option<Socket> {
    let dir = root.join("app-server-control");
    let path = dir.join("app-server-control.sock");
    let uid = unsafe { libc::getuid() };
    let private = |m: &fs::Metadata| m.uid() == uid && m.mode() & 0o077 == 0;
    let parent = fs::symlink_metadata(&dir).ok()?;
    // Codex 的控制路径可以是指向私有临时目录的链接。校验最终套接字及实际对端。
    let socket = fs::metadata(&path).ok()?;
    if !parent.is_dir() || !private(&parent) || !socket.file_type().is_socket() || !private(&socket)
    {
        return None;
    }
    let stream = UnixStream::connect(&path).await.ok()?;
    if stream.peer_cred().ok()?.uid() != uid {
        return None;
    }
    let config = WebSocketConfig::default()
        .max_message_size(Some(1 << 20))
        .max_frame_size(Some(1 << 20));
    // 仅为已连接的 UnixStream 构造 WebSocket 握手，不打开 TCP 端口。
    let (ws, _) = client_async_with_config("ws://localhost/", stream, Some(config))
        .await
        .ok()?;
    Some(ws)
}

async fn send(ws: &mut Socket, body: Value) -> Option<()> {
    ws.send(Message::text(body.to_string())).await.ok()
}
async fn request(ws: &mut Socket, id: u64, method: &str, params: Value) -> Option<Value> {
    send(ws, json!({"id":id,"method":method,"params":params})).await?;
    while let Some(msg) = ws.next().await {
        match msg.ok()? {
            Message::Text(text) => {
                let mut v: Value = serde_json::from_str(&text).ok()?;
                if v["id"] == id && v.get("method").is_none() {
                    return v.get_mut("result").map(Value::take);
                }
            }
            Message::Close(_) => return None,
            _ => (),
        }
    }
    None
}
pub async fn read(root: &Path) -> Option<Value> {
    let mut ws = connect(root).await?;
    request(&mut ws, 1, "initialize", crate::rpc::client_info()).await?;
    send(&mut ws, json!({"method":"initialized"})).await?;
    let value = request(&mut ws, 2, "account/rateLimits/read", Value::Null).await;
    let _ = ws.close(None).await;
    value
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    use tokio::net::UnixListener;
    use tokio_tungstenite::accept_async;

    fn setup() -> (tempfile::TempDir, UnixListener) {
        let home = tempfile::Builder::new()
            .prefix("jr")
            .tempdir_in("/tmp")
            .unwrap();
        let dir = home.path().join("app-server-control");
        fs::create_dir(&dir).unwrap();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
        let path = dir.join("app-server-control.sock");
        let listener = UnixListener::bind(&path).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
        (home, listener)
    }

    // 已有服务发来无关通知时只接收对应的额度答复，读取结束后主动断开，下一次刷新可重新连接。
    #[tokio::test]
    async fn short_connections() {
        let (dir, listener) = setup();
        let server = tokio::spawn(async move {
            for n in 1..=2 {
                let (stream, _) = listener.accept().await.unwrap();
                let mut ws = accept_async(stream).await.unwrap();
                for method in ["initialize", "initialized", "account/rateLimits/read"] {
                    let msg = ws.next().await.unwrap().unwrap();
                    let req: Value = serde_json::from_str(msg.to_text().unwrap()).unwrap();
                    assert_eq!(req["method"], method);
                    if method == "initialized" {
                        continue;
                    }
                    send(&mut ws, json!({"method":"notice","params":{}}))
                        .await
                        .unwrap();
                    send(&mut ws, json!({"id":req["id"],"result":{"sample":n}}))
                        .await
                        .unwrap();
                }
                assert!(ws.next().await.unwrap().unwrap().is_close());
            }
        });
        for n in 1..=2 {
            let value = tokio::time::timeout(std::time::Duration::from_secs(3), read(dir.path()))
                .await
                .unwrap()
                .unwrap();
            assert_eq!(value["sample"], n)
        }
        server.await.unwrap()
    }

    // 未安装服务、控制目录对外开放或套接字可被其他用户访问时均不能使用本机连接。
    #[tokio::test]
    async fn private_endpoint() {
        let (dir, _listener) = setup();
        let parent = dir.path().join("app-server-control");
        let path = parent.join("app-server-control.sock");
        for (dir_mode, socket_mode) in [(0o755, 0o600), (0o700, 0o666)] {
            fs::set_permissions(&parent, fs::Permissions::from_mode(dir_mode)).unwrap();
            fs::set_permissions(&path, fs::Permissions::from_mode(socket_mode)).unwrap();
            assert!(
                tokio::time::timeout(std::time::Duration::from_secs(1), read(dir.path()))
                    .await
                    .unwrap()
                    .is_none()
            );
        }
        assert!(read(dir.path().join("missing").as_path()).await.is_none())
    }
}
