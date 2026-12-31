use super::*;
use crate::http::router;
use http_body_util::{BodyExt, Full};
use hyper::{Request, body::Bytes};
use rusqlite::Connection;
use serde_json::{Value, json};
use tokio::net::{TcpListener, TcpStream};
use tokio::time::timeout;

async fn request(
    addr: std::net::SocketAddr,
    route: &str,
    body: Option<Value>,
) -> (u16, u64, Value) {
    let socket = TcpStream::connect(addr).await.unwrap();
    let (mut client, conn) =
        hyper::client::conn::http1::handshake(hyper_util::rt::TokioIo::new(socket))
            .await
            .unwrap();
    tokio::spawn(conn);
    let req = Request::builder()
        .uri(route)
        .method(if body.is_some() { "POST" } else { "GET" })
        .header("host", addr.to_string())
        .header("content-type", "application/json")
        .body(Full::new(Bytes::from(
            body.map(|b| b.to_string()).unwrap_or_default(),
        )))
        .unwrap();
    let res = client.send_request(req).await.unwrap();
    let status = res.status().as_u16();
    assert_eq!(res.headers()["cache-control"], "no-store");
    assert_eq!(res.headers()["x-junimo-instance-id"], "fixture");
    let version = res
        .headers()
        .get("x-junimo-state-version")
        .map(|h| h.to_str().unwrap().parse().unwrap())
        .unwrap_or_default();
    let data = res.into_body().collect().await.unwrap().to_bytes();
    (
        status,
        version,
        serde_json::from_slice(&data).unwrap_or_default(),
    )
}

// 隔离数据库中先发送开始和停止回调，再提交成功记录，真实 HTTP 长轮询应唤醒一次且不重放。
#[tokio::test]
async fn stop_then_commit() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let index = Connection::open(home.join("state_5.sqlite")).unwrap();
    index
        .execute_batch(
            "CREATE TABLE threads(id,name,preview,title,archived,source,updated_at_ms);
        INSERT INTO threads VALUES ('s','Title','preview','t',0,'vscode',10);",
        )
        .unwrap();
    let db = Connection::open(home.join("thread_history_1.sqlite")).unwrap();
    db.execute_batch(
        "CREATE TABLE thread_turns(thread_id,turn_id,status,completed_at,rollout_ordinal);
        INSERT INTO thread_turns VALUES('s','t','inProgress',NULL,1);",
    )
    .unwrap();
    let feed = Feed::new();
    let (_presence, apps) = watch::channel(Apps {
        codex: true,
        ..Apps::default()
    });
    let (tx, rx) = mpsc::channel(10);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let web = router(feed.clone(), home.into(), "fixture".into(), tx);
    tokio::spawn(async move { axum::serve(listener, web).await.unwrap() });
    let mut observer = feed.subscribe();
    tokio::spawn(activity(home.into(), home.into(), feed, apps, rx));
    timeout(Duration::from_secs(2), observer.changed())
        .await
        .unwrap()
        .unwrap();
    let hook = |kind: &str| {
        request(
            addr,
            "/codex/hook",
            Some(json!({"session_id":"s","turn_id":"t","hook_event_name":kind})),
        )
    };
    let (_, version, baseline) = request(addr, "/state", None).await;
    assert_eq!(baseline["activity"]["status"], "available");
    assert_eq!(baseline["activity"]["isWorking"], false);
    assert_eq!(hook("UserPromptSubmit").await.0, 204);
    let (_, v, running) = request(addr, &format!("/state?after={version}&wait=1200"), None).await;
    assert_eq!(running["activity"]["isWorking"], true);
    assert_eq!(hook("Stop").await.0, 204);
    let (_, v, stopping) = request(addr, &format!("/state?after={v}&wait=1200"), None).await;
    assert_eq!(stopping["activity"]["isWorking"], false);
    assert!(stopping["activity"]["completionEvent"].is_null());
    db.execute(
        "UPDATE thread_turns SET status='completed', completed_at=?1",
        [now_ms() / 1000],
    )
    .unwrap();
    let (status, v, finished) = request(addr, &format!("/state?after={v}&wait=2000"), None).await;
    assert_eq!(status, 200);
    assert_eq!(finished["activity"]["completionEvent"]["id"], "t");
    assert_eq!(finished["activity"]["completionEvent"]["title"], "Title");
    assert_eq!(hook("Stop").await.0, 204);
    assert_eq!(
        request(addr, &format!("/state?after={v}&wait=100"), None)
            .await
            .0,
        304
    );
    assert_eq!(hook("Unsupported").await.0, 400);
    assert_eq!(
        request(addr, "/app-shortcuts/selection", Some(json!({})))
            .await
            .0,
        403
    )
}

// 状态未变时不唤醒，两个等候者都应收到下一次实际变化且游标一致。
#[tokio::test]
async fn shared_cursor() {
    let feed = Feed::new();
    let mut a = feed.subscribe();
    let mut b = feed.subscribe();
    feed.update(|_| {});
    assert!(!a.has_changed().unwrap());
    feed.update(|s| s.activity.is_working = true);
    a.changed().await.unwrap();
    b.changed().await.unwrap();
    assert_eq!(a.borrow().0, 2);
    assert_eq!(b.borrow().0, 2)
}
