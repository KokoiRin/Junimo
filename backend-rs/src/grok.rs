use crate::{digest, quota::Quota};
use serde_json::Value;
use std::{fs, path::Path};

fn settings(path: &Path) -> Option<(String, i64)> {
    let v: Value = serde_json::from_slice(&fs::read(path).ok()?).ok()?;
    let scope = v["activeAccountScope"].as_str()?.to_string();
    let team = &v["selectedTeam"];
    let id = if team["accountScope"] == scope {
        team["teamId"].as_i64()?
    } else {
        0
    };
    Some((scope, id))
}
pub fn read(home: &Path, now: i64) -> Quota {
    let path = home.join(".grokbot/settings.json");
    let Some(account) = settings(&path) else {
        return Quota::unavailable("请打开并登录 Grok Bot");
    };
    let dir = home.join("Library/Application Support/Grok Bot/sand-client-persistence");
    for file in fs::read_dir(dir).into_iter().flatten().flatten() {
        let name = file.file_name();
        let Some(stem) = name.to_str().and_then(|v| v.strip_suffix(".blob")) else {
            continue;
        };
        let Ok(decoded) = data_encoding::BASE32_NOPAD.decode(stem.to_ascii_uppercase().as_bytes())
        else {
            continue;
        };
        let Ok(key) = std::str::from_utf8(&decoded) else {
            continue;
        };
        let Some(id) = key
            .strip_prefix("sand.client.slice.account.")
            .and_then(|v| v.strip_suffix(".weekly-usage.cache"))
        else {
            continue;
        };
        if digest(&percent_encoding::percent_decode_str(id).collect::<Vec<_>>()) != account.0
            || !file.file_type().is_ok_and(|t| t.is_file())
        {
            continue;
        }
        let cached = fs::read(file.path())
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok());
        if settings(&path) != Some(account.clone()) {
            break;
        }
        if let Some(value) = cached
            && let Some(q) = parse(&value, account.1, now)
        {
            return q;
        }
        break;
    }
    Quota::unavailable("当前账户用量不可用，请打开 Usage & Billing 刷新")
}
fn parse(cache: &Value, team: i64, now: i64) -> Option<Quota> {
    let v = &cache["value"];
    let reading = &v["reading"];
    let u = &reading["usage"];
    let at = reading["readAtMs"].as_i64()?;
    let reset = u["nextResetMs"].as_i64()?;
    let team_matches = |v: &Value| {
        if v.is_null() {
            team == 0
        } else {
            v.as_i64() == Some(team) && team > 0
        }
    };
    if !matches!(cache["schemaVersion"].as_i64(), Some(2 | 3))
        || v["kind"] != "present"
        || !team_matches(&v["selectedTeamId"])
        || u.get("readForTeamId").is_some_and(|id| !team_matches(id))
        || u["hasNonZeroIncludedLimit"] != true
        || at <= 0
        || at > now + 60000
        || at <= now - 86400000
        || v["expiresAtMs"].as_i64()? <= now
        || reset <= now
    {
        return None;
    }
    let percent = (100.0 - u["percentUsed"].as_f64()?.clamp(0., 100.)).round();
    Some(Quota::weekly(
        percent as i64,
        reset / 1000,
        at / 1000,
        "来自 Grok Bot 本机用量缓存，随原应用刷新",
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    // 两版缓存只有在所选团队和实际查询团队一致且未到重置时间时才显示读数。
    #[test]
    fn scoped() {
        for schema in [2, 3] {
            let mut data = json!({"schemaVersion":schema,"value":{"kind":"present","selectedTeamId":2,"reading":{"readAtMs":100000,"usage":{"percentUsed":32.6,"nextResetMs":200000,"hasNonZeroIncludedLimit":true}},"expiresAtMs":300000}});
            assert_eq!(
                serde_json::to_value(parse(&data, 2, 110000)).unwrap()["primary"]["remainingPercent"],
                67
            );
            assert!(parse(&data, 3, 110000).is_none());
            assert!(parse(&data, 2, 200000).is_none());
            data["value"]["reading"]["usage"]["readForTeamId"] = json!(3);
            assert!(parse(&data, 2, 110000).is_none());
        }
    }
}
