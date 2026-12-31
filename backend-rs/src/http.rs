use crate::{
    activity::Hook,
    runtime::Feed,
    shortcuts::{Error, List, Selection, Store},
};
use axum::{
    Json, Router,
    body::Bytes,
    extract::{DefaultBodyLimit, Query, Request, State},
    http::{HeaderMap, HeaderValue, StatusCode},
    middleware::{self, Next},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use serde::{Deserialize, de::DeserializeOwned};
use serde_json::json;
use std::{
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};
use tokio::sync::mpsc;

struct Server {
    feed: Feed,
    store: Store,
    instance: String,
    hooks: mpsc::Sender<Hook>,
    revision: AtomicU64,
}
type App = Arc<Server>;
#[derive(Deserialize)]
struct Poll {
    after: Option<String>,
    wait: Option<String>,
}
impl Poll {
    fn after(&self) -> Option<u64> {
        self.after.as_ref()?.parse().ok()
    }
    fn duration(&self) -> Duration {
        Duration::from_millis(
            self.wait
                .as_ref()
                .and_then(|v| v.parse::<u64>().ok())
                .unwrap_or(25000)
                .min(30000),
        )
    }
}
pub fn router(feed: Feed, dir: PathBuf, instance: String, hooks: mpsc::Sender<Hook>) -> Router {
    let app = Arc::new(Server {
        feed,
        store: Store::new(dir),
        instance,
        hooks,
        revision: AtomicU64::new(0),
    });
    Router::new()
        .route("/health", get(health))
        .route("/state", get(state))
        .route("/app-shortcuts", get(shortcuts).put(save))
        .route("/app-shortcuts/selection", post(selection))
        .route("/codex/hook", post(hook))
        .layer(DefaultBodyLimit::max(16384))
        .layer(middleware::from_fn_with_state(app.clone(), instance_header))
        .with_state(app)
}
async fn instance_header(State(app): State<App>, req: Request, next: Next) -> Response {
    let mut res = next.run(req).await;
    res.headers_mut()
        .insert("cache-control", HeaderValue::from_static("no-store"));
    if !app.instance.is_empty()
        && let Ok(id) = HeaderValue::from_str(&app.instance)
    {
        res.headers_mut().insert("x-junimo-instance-id", id);
    }
    res
}
async fn health(State(app): State<App>) -> impl IntoResponse {
    Json(json!({"status":"ok","protocolVersion":7,"instanceId":app.instance}))
}
async fn state(State(app): State<App>, Query(q): Query<Poll>) -> Response {
    let mut rx = app.feed.subscribe();
    if let Some(after) = q.after() {
        let _ = tokio::time::timeout(q.duration(), rx.wait_for(|(v, _)| *v != after)).await;
    }
    let (version, snapshot) = rx.borrow().clone();
    let mut res = if q.after() == Some(version) {
        StatusCode::NOT_MODIFIED.into_response()
    } else {
        let mut data = json!(snapshot);
        let revision = app.revision.fetch_add(1, Ordering::Relaxed) + 1;
        data["revision"] = json!(revision);
        crate::ring_trace::served(
            version,
            revision,
            snapshot.activity.is_working,
            snapshot.activity.approval_thread_id.is_some(),
        );
        Json(data).into_response()
    };
    res.headers_mut()
        .insert("x-junimo-state-version", version.into());
    res
}
impl IntoResponse for Error {
    fn into_response(self) -> Response {
        match self {
            Error::Invalid => (StatusCode::BAD_REQUEST, "应用标识、名称或切换参数无效"),
            Error::Stale => (StatusCode::CONFLICT, "收藏已更新，请刷新后重试"),
            Error::Missing => (StatusCode::PRECONDITION_REQUIRED, "请先读取最新收藏"),
            Error::Storage => (StatusCode::INTERNAL_SERVER_ERROR, "无法读写本机收藏"),
        }
        .into_response()
    }
}
async fn shortcuts(State(app): State<App>, Query(q): Query<Poll>) -> Result<Response, Error> {
    let mut rx = app.store.subscribe();
    let mut list = app.store.read().await?;
    if let Some(after) = q.after()
        && after == list.revision
    {
        let _ = tokio::time::timeout(q.duration(), rx.wait_for(|v| *v != after)).await;
        list = app.store.read().await?;
        if list.revision == after {
            return Ok(StatusCode::NOT_MODIFIED.into_response());
        }
    }
    Ok(Json(list).into_response())
}
fn decode<T: DeserializeOwned>(
    app: &Server,
    headers: &HeaderMap,
    body: &Bytes,
) -> Result<T, StatusCode> {
    if headers.contains_key("origin")
        || (!app.instance.is_empty()
            && headers
                .get("x-junimo-instance-id")
                .is_none_or(|h| h != app.instance.as_str()))
    {
        return Err(StatusCode::FORBIDDEN);
    }
    if headers
        .get("content-type")
        .is_none_or(|x| x != "application/json")
    {
        return Err(StatusCode::UNSUPPORTED_MEDIA_TYPE);
    }
    serde_json::from_slice(body).map_err(|_| StatusCode::BAD_REQUEST)
}
async fn save(
    State(app): State<App>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Response, StatusCode> {
    let list = decode::<List>(&app, &headers, &body)?;
    let saved = tokio::spawn(async move { app.store.save(list).await })
        .await
        .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
    Ok(saved.map(Json).into_response())
}
async fn selection(
    State(app): State<App>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Response, StatusCode> {
    if body.len() > 4096 {
        return Err(StatusCode::BAD_REQUEST);
    }
    let request = decode::<Selection>(&app, &headers, &body)?;
    Ok(app
        .store
        .read()
        .await
        .and_then(|l| l.select(request).map(|i| Json(json!({"item":i}))))
        .into_response())
}
async fn hook(State(app): State<App>, headers: HeaderMap, body: Bytes) -> StatusCode {
    if !headers
        .get("host")
        .and_then(|h| h.to_str().ok())
        .and_then(|s| s.parse::<std::net::SocketAddrV4>().ok())
        .is_some_and(|a| *a.ip() == std::net::Ipv4Addr::LOCALHOST)
        || headers.contains_key("origin")
        || headers
            .get("content-type")
            .is_none_or(|h| h != "application/json")
    {
        return StatusCode::FORBIDDEN;
    }
    if body.len() > 1024 {
        return StatusCode::BAD_REQUEST;
    }
    match serde_json::from_slice::<Hook>(&body) {
        Ok(h) if h.valid() => {
            if let Ok(slot) = app.hooks.try_reserve() {
                crate::ring_trace::hook(&h);
                slot.send(h);
                StatusCode::NO_CONTENT
            } else {
                StatusCode::SERVICE_UNAVAILABLE
            }
        }
        _ => StatusCode::BAD_REQUEST,
    }
}
