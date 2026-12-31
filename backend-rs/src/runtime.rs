mod quotas;
use crate::{
    activity::{Activity, Hook, Snapshot},
    gravity, history, now_ms,
    presence::{Apps, Probe},
    quota::Quota,
    rpc::Session,
    work::Work,
};
use serde::Serialize;
use std::{
    path::PathBuf,
    time::{Duration, SystemTime},
};
use tokio::{
    sync::{mpsc, watch},
    task::spawn_blocking,
    time::sleep,
};

#[derive(Default, Clone, Serialize, PartialEq)]
pub struct Surface {
    codex: Quota,
    grok: Quota,
    pub(crate) activity: Snapshot,
    antigravity: gravity::Snapshot,
}

#[derive(Clone)]
pub struct Feed(watch::Sender<(u64, Surface)>);
impl Feed {
    pub fn new() -> Self {
        Self(watch::channel((1, Surface::default())).0)
    }
    pub fn subscribe(&self) -> watch::Receiver<(u64, Surface)> {
        self.0.subscribe()
    }
    fn update(&self, change: impl FnOnce(&mut Surface)) {
        self.0.send_if_modified(|(version, s)| {
            let old = s.clone();
            change(s);
            if *s == old {
                return false;
            }
            *version += 1;
            true
        });
    }
}
type Presence = watch::Receiver<Apps>;
fn codex_home(home: &std::path::Path) -> PathBuf {
    std::env::var_os("CODEX_HOME")
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".codex"))
}

pub fn start(home: PathBuf, feed: Feed, hooks: mpsc::Receiver<Hook>) {
    let (tx, rx) = watch::channel(Apps::default());
    let f = feed.clone();
    tokio::spawn(async move {
        let mut probe = Probe::default();
        loop {
            let Ok((next, apps)) = spawn_blocking(move || {
                let apps = probe.read();
                (probe, apps)
            })
            .await
            else {
                return;
            };
            probe = next;
            if let Some(apps) = apps {
                f.update(|s| {
                    s.codex.is_app_running = Some(apps.codex);
                    s.grok.is_app_running = Some(apps.grok);
                    s.antigravity.is_app_running = Some(apps.gravity);
                });
                tx.send_if_modified(|old| {
                    let changed = *old != apps;
                    *old = apps;
                    changed
                });
            }
            sleep(Duration::from_secs(2)).await;
        }
    });
    let db = codex_home(&home);
    tokio::spawn(activity(home.clone(), db, feed.clone(), rx.clone(), hooks));
    tokio::spawn(gravity_loop(home.clone(), feed.clone(), rx.clone()));
    quotas::start(home, feed, rx);
}
async fn gravity_loop(home: PathBuf, feed: Feed, apps: Presence) {
    let started = SystemTime::now();
    let mut monitor = gravity::Monitor::default();
    loop {
        let dir = home.clone();
        let running = apps.borrow().gravity;
        let Ok((next, mut value)) = spawn_blocking(move || {
            let v = monitor.refresh(&dir, running, started, SystemTime::now());
            (monitor, v)
        })
        .await
        else {
            return;
        };
        monitor = next;
        if apps.borrow().gravity == running {
            feed.update(|s| {
                value.weekly_quota = s.antigravity.weekly_quota.clone();
                s.antigravity = value
            });
        }
        sleep(Duration::from_secs(2)).await;
    }
}
fn publish_activity(
    feed: &Feed,
    model: &Activity,
    trace: &mut crate::ring_trace::Trace,
    trigger: &str,
) {
    feed.update(|s| s.activity = model.snapshot.clone());
    trace.publish(model, trigger, feed.0.borrow().0);
}
async fn activity(
    home: PathBuf,
    db: PathBuf,
    feed: Feed,
    mut apps: Presence,
    mut hooks: mpsc::Receiver<Hook>,
) {
    let mut model = Activity::default();
    let mut trace = crate::ring_trace::Trace::default();
    let mut work = Work::default();
    let mut active = false;
    loop {
        if !apps.borrow().codex {
            if active {
                model = Activity::default();
                work = Work::default();
                trace.observed(&work, &[], "offline");
                publish_activity(&feed, &model, &mut trace, "exit");
                active = false;
            }
            tokio::select! {
                result = apps.changed() => if result.is_err() { return },
                Some(h) = hooks.recv() => model.hook(h,now_ms())
            }
            continue;
        }
        active = true;
        let targets = model.targets();
        let requests = model.approvals.clone();
        let path = db.clone();
        let user = home.clone();
        let scan_at = now_ms();
        let Ok((next, working, mut obs, targets)) = spawn_blocking(move || {
            let running = work.refresh(&user, scan_at);
            let obs = history::observe(&path, &targets, &requests);
            (work, running, obs, targets)
        })
        .await
        else {
            return;
        };
        work = next;
        trace.observed(
            &work,
            &obs.active_writers,
            if obs.threads.is_some() {
                "sqlite"
            } else {
                "rpc"
            },
        );
        let working = working || !obs.active_writers.is_empty();
        model.check_approvals(&obs.waiting, work.reply, scan_at);
        if obs.threads.is_none() {
            model.scan(None, working, scan_at);
            publish_activity(&feed, &model, &mut trace, "fallback");
            tokio::select! {
                fallback = Session::fallback(&home, &targets) => obs.threads = fallback,
                Some(h) = hooks.recv() => {
                    model.hook(h, now_ms());
                    publish_activity(&feed,&model,&mut trace,"hook");
                    continue
                },
                _ = apps.changed() => continue
            }
        }
        if !apps.borrow().codex {
            continue;
        }
        model.scan(obs.threads.as_deref(), working, now_ms());
        publish_activity(&feed, &model, &mut trace, "scan");
        tokio::select! {
            _ = sleep(model.interval(now_ms())) => (),
            result = apps.changed() => if result.is_err() { return },
            Some(h) = hooks.recv() => {
                model.hook(h, now_ms());
                while let Ok(h) = hooks.try_recv() { model.hook(h, now_ms()) }
                publish_activity(&feed,&model,&mut trace,"hook")
            }
        }
    }
}

#[cfg(test)]
mod tests;
