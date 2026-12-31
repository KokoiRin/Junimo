use serde::{Deserialize, Serialize};
use std::{
    collections::HashSet,
    fs, io,
    path::{Path, PathBuf},
};
use tokio::sync::{Mutex, watch};

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Item {
    bundle_id: String,
    name: String,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct List {
    items: Vec<Item>,
    #[serde(default)]
    pub revision: u64,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Selection {
    revision: u64,
    #[serde(default)]
    visible_count: usize,
    visible_ids: Option<Vec<String>>,
    #[serde(default)]
    active_id: String,
    direction: i8,
}
#[derive(Debug, PartialEq)]
pub enum Error {
    Invalid,
    Stale,
    Missing,
    Storage,
}
impl From<io::Error> for Error {
    fn from(_: io::Error) -> Self {
        Self::Storage
    }
}

impl List {
    fn valid(&self) -> bool {
        let mut seen = HashSet::new();
        self.items.len() <= 12
            && self.items.iter().all(|item| {
                let id = &item.bundle_id;
                id.len() <= 255
                    && id.contains('.')
                    && id.split('.').all(|s| {
                        !s.is_empty() && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
                    })
                    && (1..=512).contains(&item.name.len())
                    && seen.insert(id)
            })
    }
    pub fn select(&self, req: Selection) -> Result<Option<&Item>, Error> {
        if !matches!(req.direction, -1 | 1) {
            return Err(Error::Invalid);
        }
        if req.revision != self.revision {
            return Err(Error::Stale);
        }
        let visible: Vec<_> = if let Some(ids) = req.visible_ids {
            let ids: HashSet<_> = ids.into_iter().collect();
            let v: Vec<_> = self
                .items
                .iter()
                .filter(|i| ids.contains(&i.bundle_id))
                .collect();
            if v.len() != ids.len() {
                return Err(Error::Invalid);
            }
            v
        } else {
            self.items
                .get(..req.visible_count)
                .ok_or(Error::Invalid)?
                .iter()
                .collect()
        };
        if visible.is_empty() {
            return Ok(None);
        }
        let n = visible.len();
        let index = visible.iter().position(|i| i.bundle_id == req.active_id);
        let target = if req.direction == 1 {
            index.map_or(0, |i| (i + 1) % n)
        } else {
            (index.unwrap_or(0) + n - 1) % n
        };
        Ok(Some(visible[target]))
    }
    fn load(dir: &Path) -> Result<Self, Error> {
        match fs::read(dir.join("app-shortcuts.json")) {
            Ok(data) => {
                let mut list: List = serde_json::from_slice(&data).map_err(|_| Error::Storage)?;
                if !list.valid() {
                    return Err(Error::Storage);
                }
                list.revision = list.revision.max(1);
                return Ok(list);
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => (),
            Err(e) => return Err(e.into()),
        }
        let mut items = vec![];
        match fs::read(dir.join("quick-launch.json")) {
            Ok(data) => {
                let legacy: serde_json::Value =
                    serde_json::from_slice(&data).map_err(|_| Error::Storage)?;
                for item in legacy["items"].as_array().ok_or(Error::Storage)? {
                    if item["type"] != "application" {
                        continue;
                    }
                    let bundle_id = item["target"]
                        .as_str()
                        .unwrap_or_default()
                        .trim()
                        .to_string();
                    let name = item["title"]
                        .as_str()
                        .unwrap_or_default()
                        .trim()
                        .to_string();
                    if !items.iter().any(|i: &Item| i.bundle_id == bundle_id) {
                        items.push(Item { bundle_id, name })
                    }
                }
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => items.push(Item {
                bundle_id: "com.openai.codex".into(),
                name: "Codex".into(),
            }),
            Err(e) => return Err(e.into()),
        }
        let list = Self { items, revision: 1 };
        if !list.valid() {
            return Err(Error::Storage);
        }
        list.persist(dir)?;
        Ok(list)
    }
    fn persist(&self, dir: &Path) -> io::Result<()> {
        use std::os::unix::fs::DirBuilderExt;
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir)?;
        let file = tempfile::NamedTempFile::new_in(dir)?;
        serde_json::to_writer_pretty(file.as_file(), self)?;
        file.as_file().sync_all()?;
        file.persist(dir.join("app-shortcuts.json"))?;
        Ok(())
    }
}

// 每次写入由一个独立任务持有锁，客户端中途断开也要完成磁盘与内存的同步。
pub struct Store {
    dir: PathBuf,
    current: Mutex<Option<List>>,
    changed: watch::Sender<u64>,
}
impl Store {
    pub fn new(dir: PathBuf) -> Self {
        Self {
            dir,
            current: Mutex::new(None),
            changed: watch::channel(0).0,
        }
    }
    pub fn subscribe(&self) -> watch::Receiver<u64> {
        self.changed.subscribe()
    }
    pub async fn read(&self) -> Result<List, Error> {
        let mut guard = self.current.lock().await;
        if let Some(list) = guard.as_ref() {
            return Ok(list.clone());
        }
        let dir = self.dir.clone();
        let list = tokio::task::spawn_blocking(move || List::load(&dir))
            .await
            .map_err(|_| Error::Storage)??;
        self.changed.send_replace(list.revision);
        *guard = Some(list.clone());
        Ok(list)
    }
    pub async fn save(&self, mut list: List) -> Result<List, Error> {
        if !list.valid() {
            return Err(Error::Invalid);
        }
        if list.revision == 0 {
            return Err(Error::Missing);
        }
        self.read().await?;
        let mut guard = self.current.lock().await;
        if guard.as_ref().map(|l| l.revision) != Some(list.revision) {
            return Err(Error::Stale);
        }
        list.revision = list.revision.checked_add(1).ok_or(Error::Storage)?;
        let dir = self.dir.clone();
        let list = tokio::task::spawn_blocking(move || list.persist(&dir).map(|_| list))
            .await
            .map_err(|_| Error::Storage)??;
        *guard = Some(list.clone());
        self.changed.send_replace(list.revision);
        Ok(list)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    fn list() -> List {
        serde_json::from_value(json!({"revision":1,"items":[{"bundleId":"a.a","name":"A"},{"bundleId":"b.b","name":"B"},{"bundleId":"c.c","name":"C"}]})).unwrap()
    }
    // 隐藏中间应用、前台未收藏和空窗口栏都按实际可见范围循环，错误方向和过期版本必须被拒绝。
    #[test]
    fn visible() {
        let l = list();
        let request = |v| {
            l.select(serde_json::from_value(v).unwrap())
                .map(|i| i.map(|i| i.name.as_str()))
        };
        for (active, direction, want) in [
            ("a.a", 1, "C"),
            ("c.c", 1, "A"),
            ("a.a", -1, "C"),
            ("", -1, "C"),
            ("", 1, "A"),
        ] {
            assert_eq!(
                request(
                    json!({"revision":1,"visibleIds":["c.c","a.a"],"direction":direction,"activeId":active})
                ),
                Ok(Some(want))
            );
        }
        assert_eq!(
            request(json!({"revision":1,"visibleIds":[],"direction":1})),
            Ok(None)
        );
        assert_eq!(
            request(json!({"revision":1,"visibleIds":["x.x"],"direction":1})),
            Err(Error::Invalid)
        );
        assert_eq!(
            request(json!({"revision":1,"visibleCount":4,"direction":1})),
            Err(Error::Invalid)
        );
        assert_eq!(
            request(json!({"revision":2,"direction":1})),
            Err(Error::Stale)
        );
        assert_eq!(
            request(json!({"revision":1,"direction":0})),
            Err(Error::Invalid)
        );
    }
    // 首次仅导入去重后的旧应用，清空并重启也不应把旧入口加回来。
    #[tokio::test]
    async fn import() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join("quick-launch.json"),r#"{"items":[{"type":"url"},{"type":"application","title":" A ","target":"a.a"},{"type":"application","title":"B","target":"a.a"}]}"#).unwrap();
        let store = Store::new(dir.path().into());
        let mut l = store.read().await.unwrap();
        assert_eq!(l.items.len(), 1);
        assert_eq!(l.items[0].name, "A");
        l.items.clear();
        store.save(l).await.unwrap();
        assert!(
            Store::new(dir.path().into())
                .read()
                .await
                .unwrap()
                .items
                .is_empty()
        )
    }
    // 两个写入者使用同一版本并发提交时只接受一个，重复 ID 和无版本写入都不能覆盖成功结果。
    #[tokio::test]
    async fn conflict() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::new(dir.path().into());
        let (a, b) = tokio::join!(store.save(list()), store.save(list()));
        assert_eq!(a.is_ok() as u8 + b.is_ok() as u8, 1);
        assert_eq!(a.err().or(b.err()), Some(Error::Stale));
        let mut l = list();
        l.revision = 0;
        assert_eq!(store.save(l).await.unwrap_err(), Error::Missing);
        let mut l = list();
        l.revision = 2;
        l.items.push(l.items[0].clone());
        assert_eq!(store.save(l).await.unwrap_err(), Error::Invalid);
        assert_eq!(store.read().await.unwrap().revision, 2);
    }
}
