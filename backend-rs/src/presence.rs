//! 一次枚举当前用户进程，三个来源共享。只对候选应用读取额外信息。
use std::{collections::HashMap, path::Path, process::Command};
#[derive(Default, Clone, Copy, Debug, PartialEq)]
pub struct Apps {
    pub codex: bool,
    pub grok: bool,
    pub gravity: bool,
}
#[derive(Default)]
pub struct Probe {
    known: HashMap<String, bool>,
}
impl Probe {
    pub fn read(&mut self) -> Option<Apps> {
        let mut apps = Apps::default();
        let mut cli = Vec::new();
        const PROC_UID_ONLY: u32 = 4;
        let mut pids = [0_i32; 8192];
        // libproc 的缓冲区大小和返回值都是字节数。只读取初始化过的范围。
        let size = unsafe {
            libc::proc_listpids(
                PROC_UID_ONLY,
                libc::getuid(),
                pids.as_mut_ptr().cast(),
                std::mem::size_of_val(&pids) as i32,
            )
        };
        if size <= 0 {
            return None;
        }
        for &pid in pids.iter().take(size as usize / 4).filter(|&&pid| pid > 0) {
            let mut buf = [0u8; 1024];
            let n = unsafe { libc::proc_name(pid, buf.as_mut_ptr().cast(), buf.len() as u32) };
            if n <= 0 {
                continue;
            }
            match &buf[..n as usize] {
                b"Grok Bot" => apps.grok = true,
                b"Antigravity" => apps.gravity = true,
                b"ChatGPT" | b"Codex" if !apps.codex => {
                    let mut path = [0u8; 4096];
                    let len = unsafe {
                        libc::proc_pidpath(pid, path.as_mut_ptr().cast(), path.len() as u32)
                    };
                    if len <= 0 {
                        continue;
                    }
                    let path = String::from_utf8_lossy(&path[..len as usize]);
                    if let Some((app, exe)) = path.rsplit_once(".app/Contents/MacOS/")
                        && matches!(exe, "ChatGPT" | "Codex")
                    {
                        apps.codex = *self.known.entry(app.into()).or_insert_with(|| {
                            Command::new("/usr/bin/plutil")
                                .args([
                                    "-extract",
                                    "CFBundleIdentifier",
                                    "raw",
                                    &format!("{app}.app/Contents/Info.plist"),
                                ])
                                .output()
                                .is_ok_and(|out| {
                                    out.status.success()
                                        && out.stdout.trim_ascii() == b"com.openai.codex"
                                })
                        });
                    }
                }
                b"codex" if !apps.codex => cli.push(pid.to_string()),
                _ => (),
            }
        }
        // 已确认桌面端时无需读取 CLI 参数，否则一次查询所有候选并排除 app-server。
        if !apps.codex && !cli.is_empty() {
            let out = Command::new("/bin/ps")
                .args(["-ww", "-p", &cli.join(","), "-o", "ppid=,args="])
                .output()
                .ok()?;
            apps.codex = String::from_utf8_lossy(&out.stdout).lines().any(|s| {
                let mut fields = s.split_whitespace();
                fields.next().and_then(|p| p.parse::<u32>().ok()) != Some(std::process::id())
                    && fields.next().is_some_and(|name| {
                        Path::new(name).file_name().is_some_and(|f| f == "codex")
                    })
                    && !fields.any(|s| s == "app-server")
            });
        }
        Some(apps)
    }
}
