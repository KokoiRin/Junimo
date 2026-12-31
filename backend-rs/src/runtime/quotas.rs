//! 每个来源独立拥有连接和缓存。暂停、恢复、刷新间隔由同一个调度器管理。
use super::{Apps, Feed, Presence, Surface};
use crate::{
    daemon, gemini, grok, now_ms,
    quota::{CodexQuota, Quota},
    rpc::Session,
};
use std::{
    path::{Path, PathBuf},
    time::Duration,
};
use tokio::{
    task::spawn_blocking,
    time::{sleep, timeout},
};

trait Provider: Default + Send + 'static {
    const INTERVAL: Duration = Duration::from_secs(30);
    fn active(apps: Apps) -> bool;
    fn publish(surface: &mut Surface, value: Quota);
    fn read(&mut self, home: &Path) -> impl Future<Output = Quota> + Send;
}

async fn monitor<P: Provider>(home: PathBuf, feed: Feed, mut apps: Presence) {
    while apps.wait_for(|a| P::active(*a)).await.is_ok() {
        // 整个采集循环在退出时取消，丢弃属于上次启动的连接与旧读数。
        let run = async {
            let mut provider = P::default();
            loop {
                let value = provider.read(&home).await;
                feed.update(|s| P::publish(s, value));
                sleep(P::INTERVAL).await;
            }
        };
        tokio::select! {
            biased;
            _ = apps.wait_for(|a| !P::active(*a)) => {},
            _ = run => return
        }
    }
}
pub(super) fn start(home: PathBuf, feed: Feed, apps: Presence) {
    tokio::spawn(monitor::<Codex>(home.clone(), feed.clone(), apps.clone()));
    tokio::spawn(monitor::<Grok>(home.clone(), feed.clone(), apps.clone()));
    tokio::spawn(monitor::<Gemini>(home, feed, apps));
}

#[derive(Default)]
struct Codex {
    cache: CodexQuota,
}
impl Provider for Codex {
    fn active(a: Apps) -> bool {
        a.codex
    }
    fn publish(s: &mut Surface, mut value: Quota) {
        value.is_app_running = Some(true);
        s.codex = value
    }
    async fn read(&mut self, home: &Path) -> Quota {
        // 常规刷新只连接已有服务。兼容旧版时也只在本次请求内持有进程。
        let root = super::codex_home(home);
        let result = timeout(Duration::from_secs(40), async {
            if let Ok(Some(value)) = timeout(Duration::from_secs(6), daemon::read(&root)).await {
                return Some(value);
            }
            Session::read_quota(home).await
        })
        .await
        .ok()
        .flatten();
        self.cache.refresh(result.as_ref(), now_ms() / 1000)
    }
}
#[derive(Default)]
struct Grok;
impl Provider for Grok {
    fn active(a: Apps) -> bool {
        a.grok
    }
    fn publish(s: &mut Surface, mut value: Quota) {
        value.is_app_running = Some(true);
        s.grok = value
    }
    async fn read(&mut self, home: &Path) -> Quota {
        let path = home.to_owned();
        spawn_blocking(move || grok::read(&path, now_ms()))
            .await
            .unwrap_or_else(|_| Quota::unavailable("Grok Bot 读取失败"))
    }
}
#[derive(Default)]
struct Gemini;
impl Provider for Gemini {
    const INTERVAL: Duration = Duration::from_secs(60);
    fn active(a: Apps) -> bool {
        a.gravity
    }
    fn publish(s: &mut Surface, value: Quota) {
        s.antigravity.weekly_quota = value
    }
    async fn read(&mut self, home: &Path) -> Quota {
        timeout(Duration::from_secs(8), gemini::query(home))
            .await
            .ok()
            .flatten()
            .unwrap_or_else(|| Quota::unavailable("等待 Antigravity 提供每周额度"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::sync::watch;
    static LIVE: AtomicUsize = AtomicUsize::new(0);
    struct Slow;
    impl Default for Slow {
        fn default() -> Self {
            LIVE.fetch_add(1, Ordering::SeqCst);
            Self
        }
    }
    impl Drop for Slow {
        fn drop(&mut self) {
            LIVE.fetch_sub(1, Ordering::SeqCst);
        }
    }
    impl Provider for Slow {
        fn active(a: Apps) -> bool {
            a.codex
        }
        fn publish(_: &mut Surface, _: Quota) {
            panic!("退出后不应发布未完成的查询")
        }
        async fn read(&mut self, _: &Path) -> Quota {
            std::future::pending().await
        }
    }
    // 目标应用未启动时不采集，打开后即使查询一直无响应，退出也应释放资源，重启可以重新采集。
    #[tokio::test]
    async fn cancel_in_flight() {
        let (tx, rx) = watch::channel(Apps::default());
        let task = tokio::spawn(monitor::<Slow>(PathBuf::new(), Feed::new(), rx));
        for active in [false, true, false, true, false] {
            tx.send_modify(|a| a.codex = active);
            tokio::task::yield_now().await;
            assert_eq!(LIVE.load(Ordering::SeqCst), usize::from(active))
        }
        drop(tx);
        task.await.unwrap()
    }
}
