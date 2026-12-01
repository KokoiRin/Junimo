"""Compare fresh macOS probe results. Invoked by scripts/verify_ci.sh after building."""
import argparse
import json
import math
import os
import platform
import statistics
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUTPUT = ROOT / ".build" / "perf"
# 显著上升须同时超过绝对变化下限与相对变化比例，以免接近零的读数频繁告警。
BUDGETS = {
    # metric: (title, unit, absolute increase, relative increase)
    "ring_idle": ("静止圆环 CPU", "%", 1.0, 0.35),
    "ring_work": ("转动圆环 CPU", "%", 2.0, 0.35),
    "ring_peak_rss": ("圆环测试进程峰值 RSS", "MiB", 24, 0.30),
    "current_go_cpu": ("Go 活动采集 CPU", "%", 1.0, 0.50),
    "current_cpu": ("Codex 子进程 CPU", "%", 2.0, 0.50),
    "current_rss": ("Codex 子进程 RSS", "MiB", 24, 0.30),
    "current_scan": ("会话扫描耗时", "ms", 50, 0.50),
    "current_delay": ("后端完成事件延迟", "s", 0.75, 0.25),
}


def command(*args):
    return subprocess.check_output(args, cwd=ROOT, text=True, timeout=90).strip()


def collect():
    print("正在采样半满绿环，约 36 秒……", flush=True)
    samples = json.loads(command(ROOT / ".build/direct/JunimoVisualTests", "--perf-rings"))
    print("正在比较 Codex 回调与定时补查……", flush=True)
    with tempfile.TemporaryDirectory(dir=OUTPUT) as tmp:
        path = Path(tmp) / "polling.json"
        subprocess.run(["go", "test", "./backend/internal/companion", "-run", "^TestLocalPollingPerformance$",
                        "-count=1"], cwd=ROOT, check=True,
                       env={**os.environ, "JUNIMO_PERF_REPORT": str(path),
                            "GOCACHE": str(ROOT / ".build/direct/go-build-cache")})
        polling = json.loads(path.read_text())
    samples.update(polling["metrics"])
    for key in BUDGETS:
        if not samples[key] or not all(math.isfinite(v) and v >= 0 for v in samples[key]):
            raise ValueError(f"无效采样 {key}")
    return {
        "environment": {"scenario": 2, "model": command("sysctl", "-n", "hw.model"),
                        "scale": samples.pop("scale")[0], "refresh_hz": samples.pop("refresh_hz")[0],
                        "cpu": command("sysctl", "-n", "machdep.cpu.brand_string"),
                        "macOS": platform.mac_ver()[0], "codex": polling["codex"]},
        "time": datetime.now(timezone.utc).isoformat(),
        "commit": command("git", "rev-parse", "--short", "HEAD"),
        "dirty": bool(command("git", "status", "--porcelain")),
        "samples": samples,
    }


def save(path, report):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as file:
        json.dump(report, file, indent=2, ensure_ascii=False, allow_nan=False)
        file.write("\n")
    os.replace(file.name, path)


def compare(report, baseline):
    if baseline and report["environment"] != baseline["environment"]:
        raise ValueError("本机采样环境已变化，请核对 latest.json 与基线中的 environment 后重新建立基线")
    failed = False
    samples = report["samples"]
    for key, (title, unit, floor, ratio) in BUDGETS.items():
        now = statistics.median(samples[key])
        line = f"{title}  {now:.2f} {unit}"
        if baseline:
            before = statistics.median(baseline["samples"][key])
            limit = before + max(floor, before * ratio)
            line += f"  (基线 {before:.2f}，告警线 {limit:.2f})"
            if now > limit:
                failed = True
                line += "  ↑ 明显劣化"
        print(line)
    print(f"查询间隔加倍时，Codex 子进程 CPU 为 {samples['double_cpu'][0]:.2f}%，"
          f"模拟完成事件延迟中位数为 {statistics.median(samples['double_delay']):.2f} 秒")
    print(f"回调模式静置 12 秒，后台补查 {int(samples['hook_idle_scans'][0])} 次，"
          f"Codex 子进程 CPU 为 {samples['hook_idle_cpu'][0]:.2f}%，"
          f"模拟 Stop 到确认完成用时 {samples['hook_delay'][0]:.2f} 秒")
    return 1 if failed else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", action="store_true")
    args = parser.parse_args()
    OUTPUT.mkdir(parents=True, exist_ok=True)
    path = OUTPUT / "baseline.json"
    if not args.baseline and not path.is_file():
        raise ValueError("缺少本机基线，请先运行 scripts/verify_ci.sh --perf-baseline")
    baseline = None if args.baseline else json.loads(path.read_text())
    report = collect()
    save(OUTPUT / "latest.json", report)
    result = compare(report, baseline)
    if args.baseline:
        save(path, report)
        print(f"已保存本机基线 {path}")
    return result


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        sys.exit(f"性能检查未完成，{error}")
