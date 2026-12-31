mod activity;
mod daemon;
mod gemini;
mod gravity;
mod grok;
mod history;
mod http;
mod presence;
mod quota;
mod ring_trace;
mod rpc;
mod runtime;
mod shortcuts;
mod work;
use axum::serve::ListenerExt;
use sha2::{Digest, Sha256};
use std::{
    env,
    io::{self, Read},
    path::PathBuf,
    time::Duration,
};
use tokio::signal::unix::{SignalKind, signal};

fn digest(data: &[u8]) -> String {
    format!("{:x}", Sha256::digest(data))
}
fn now_ms() -> i64 {
    (time::OffsetDateTime::now_utc().unix_timestamp_nanos() / 1000000) as i64
}
async fn forward(data: &[u8]) -> Option<()> {
    use hyper::body::Bytes;
    let hook: activity::Hook = serde_json::from_slice(data).ok()?;
    if !hook.valid() {
        return None;
    }
    let socket = tokio::net::TcpStream::connect("127.0.0.1:44832")
        .await
        .ok()?;
    let (mut send, conn) =
        hyper::client::conn::http1::handshake(hyper_util::rt::TokioIo::new(socket))
            .await
            .ok()?;
    tokio::spawn(conn);
    let req = hyper::Request::post("/codex/hook")
        .header("host", "127.0.0.1:44832")
        .header("content-type", "application/json")
        .body(http_body_util::Full::new(Bytes::from(
            serde_json::to_vec(&hook).ok()?,
        )))
        .ok()?;
    send.send_request(req).await.ok()?;
    Some(())
}
#[tokio::main(flavor = "current_thread")]
async fn main() -> io::Result<()> {
    let home = PathBuf::from(env::var_os("HOME").ok_or(io::ErrorKind::NotFound)?);
    let args: Vec<_> = env::args().skip(1).collect();
    if !args.is_empty() {
        let mut data = vec![];
        match args.as_slice() {
            [cmd] if cmd == "codex-hook" => {
                let _ = io::stdin().take(8 << 20).read_to_end(&mut data);
                let _ = tokio::time::timeout(Duration::from_millis(300), forward(&data)).await;
                println!("{{}}")
            }
            [cmd] if cmd == "antigravity-stop" => {
                let _ = io::stdin().take(4 << 20).read_to_end(&mut data);
                gravity::record(&home, &data);
                println!(r#"{{"decision":"allow"}}"#)
            }
            _ => std::process::exit(2),
        }
        return Ok(());
    }
    let parent = unsafe { libc::getppid() };
    let mut term = signal(SignalKind::terminate())?;
    let mut interrupt = signal(SignalKind::interrupt())?;
    let instance = env::var("JUNIMO_INSTANCE_ID").unwrap_or_default();
    let managed = !instance.is_empty();
    let dir = env::var_os("JUNIMO_DATA_DIR")
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join("Library/Application Support/Junimo"));
    let port = env::var("JUNIMO_BACKEND_PORT")
        .unwrap_or_else(|_| "44832".into())
        .parse::<u16>()
        .map_err(|_| io::ErrorKind::InvalidInput)?;
    let socket = tokio::net::TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, port)).await?;
    let socket = socket.tap_io(|stream| {
        let _ = stream.set_nodelay(true);
    });
    ring_trace::start(parent);
    let feed = runtime::Feed::new();
    let (tx, rx) = tokio::sync::mpsc::channel(128);
    let router = http::router(feed.clone(), dir, instance, tx);
    runtime::start(home, feed, rx);
    tokio::select! {
        result=axum::serve(socket,router)=>result,
        _=term.recv()=>Ok(()),_=interrupt.recv()=>Ok(()),
        _=async{while parent>1 && unsafe{libc::getppid()}==parent{tokio::time::sleep(Duration::from_millis(500)).await}},if managed=>Ok(())
    }
}
