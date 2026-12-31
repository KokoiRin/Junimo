use serde::Serialize;
use serde_json::Value;
use time::{OffsetDateTime, format_description::well_known::Rfc3339};

pub const WEEK: i64 = 10080;
#[derive(Clone, Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Window {
    remaining_percent: i64,
    window_duration_minutes: i64,
    resets_at: i64,
}
#[derive(Clone, Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Quota {
    pub status: &'static str,
    primary: Option<Window>,
    message: String,
    refreshed_at: Option<String>,
    pub is_app_running: Option<bool>,
}
impl Default for Quota {
    fn default() -> Self {
        Self {
            status: "loading",
            primary: None,
            message: String::new(),
            refreshed_at: None,
            is_app_running: None,
        }
    }
}
impl Quota {
    pub fn weekly(remaining: i64, reset: i64, at: i64, source: &str) -> Self {
        let stamp = OffsetDateTime::from_unix_timestamp(at)
            .ok()
            .and_then(|t| t.format(&Rfc3339).ok());
        Self {
            status: "available",
            primary: Some(Window {
                remaining_percent: remaining.clamp(0, 100),
                window_duration_minutes: WEEK,
                resets_at: reset,
            }),
            refreshed_at: stamp,
            message: source.into(),
            is_app_running: None,
        }
    }
    pub fn unavailable(message: &str) -> Self {
        Self {
            status: "unavailable",
            message: message.into(),
            ..Self::default()
        }
    }
}

#[derive(Default)]
pub struct CodexQuota {
    last: Option<(i64, Quota)>,
}
impl CodexQuota {
    pub fn refresh(&mut self, response: Option<&Value>, now: i64) -> Quota {
        let Some(result) = response else {
            if let Some((at, previous)) = &self.last
                && (0..300).contains(&(now - at))
                && previous
                    .primary
                    .as_ref()
                    .is_some_and(|w| w.resets_at == 0 || w.resets_at > now)
            {
                return Quota {
                    message: "周额度刷新失败，显示上次读数。".into(),
                    ..previous.clone()
                };
            }
            return Quota::unavailable("Codex 周额度查询失败");
        };
        self.last = None;
        let bucket = result["rateLimitsByLimitId"]
            .get("codex")
            .unwrap_or(&result["rateLimits"]);
        if bucket["limitId"]
            .as_str()
            .is_some_and(|s| !s.is_empty() && s != "codex")
        {
            return Quota::unavailable("未找到 Codex 通用额度");
        }
        for key in ["primary", "secondary"] {
            let w = &bucket[key];
            if w["windowDurationMins"] == WEEK
                && let Some(used) = w["usedPercent"].as_i64()
            {
                let q = Quota::weekly(
                    100 - used.clamp(0, 100),
                    w["resetsAt"].as_i64().unwrap_or_default(),
                    now,
                    "",
                );
                self.last = Some((now, q.clone()));
                return q;
            }
        }
        Quota::unavailable("未找到 Codex 周额度")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    // Codex 通用周窗口优先于五小时和其他模型，网络失败仅可在五分钟内且重置前沿用上次读数。
    #[test]
    fn weekly_grace() {
        let mut cache = CodexQuota::default();
        let mut payload = json!({"rateLimitsByLimitId":{"codex":{"primary":{"windowDurationMins":300,"usedPercent":1},"secondary":{"windowDurationMins":10080,"usedPercent":34,"resetsAt":500}}}});
        let q = cache.refresh(Some(&payload), 100);
        assert_eq!(q.primary.as_ref().unwrap().remaining_percent, 66);
        assert_eq!(cache.refresh(None, 399).refreshed_at, q.refreshed_at);
        assert_eq!(cache.refresh(None, 400).status, "unavailable");
        cache.refresh(Some(&payload), 450);
        assert_eq!(cache.refresh(None, 500).status, "unavailable");
        payload["rateLimitsByLimitId"]["codex"]["secondary"] = Value::Null;
        assert_eq!(cache.refresh(Some(&payload), 460).status, "unavailable");
        assert_eq!(cache.refresh(None, 461).status, "unavailable");
    }
    // 仅提供其他模型额度时不能误作 Codex 额度，越界用量会被限制在百分比范围内。
    #[test]
    fn limit_id() {
        for (id, used, want) in [
            ("other", 40, None),
            ("codex", 120, Some(0)),
            ("codex", -1, Some(100)),
        ] {
            let q=CodexQuota::default().refresh(Some(&json!({"rateLimits":{"limitId":id,"primary":{"windowDurationMins":10080,"usedPercent":used}}})),100);
            assert_eq!(q.primary.map(|w| w.remaining_percent), want);
        }
    }
}
