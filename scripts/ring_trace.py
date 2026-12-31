#!/usr/bin/env python3
"""将 Junimo 采集、传输、界面和 Core Animation 的记录按本地时间合并。"""
import argparse
import json
from datetime import datetime
from pathlib import Path

EVENTS = {
    "shell_start": "外壳启动", "shell_stop": "外壳退出", "backend_start": "后端启动",
    "decision": "状态变化", "sample": "定时复核", "hook": "收到回调", "served": "后端返回",
    "applied": "界面采用", "rejected": "拒绝旧版", "unchanged": "轮询无变化",
    "connect_failed": "连接失败", "read_failed": "读取失败", "spin_start": "图层开转",
    "spin_stop": "图层停转", "audit": "图层复核", "mismatch": "图层异常",
}
MOTION = {"spin_start", "spin_stop", "mismatch", "shell_start", "shell_stop", "rejected", "read_failed"}


def entries(directory):
    for source in ("backend", "shell"):
        for suffix in (".1", ""):
            file = directory / f"ring-{source}.jsonl{suffix}"
            try:
                with file.open("rb") as data:
                    for line in data:
                        try:
                            row = json.loads(line)
                            if isinstance(row, dict) and isinstance(row.get("ms"), int) and row.get("event") in EVENTS:
                                yield row
                        except (ValueError, TypeError):
                            continue  # 写入过程中末行可能不完整。
            except FileNotFoundError:
                continue


def describe(row, states):
    event, shell = row["event"], row.get("shell")
    stamp = datetime.fromtimestamp(row["ms"] / 1000).isoformat(" ", timespec="milliseconds")
    fields = [stamp, f"pid={shell}", EVENTS[event]]
    if event == "applied":
        states[shell] = row
    if event.startswith("spin_") and row.get("layer", "").startswith("codex."):
        snapshot = states.get(shell)
        if snapshot:
            fields.append("界面工作中" if snapshot["working"] else "界面空闲")
    if "working" in row:
        fields.append("工作中" if row["working"] else "空闲")
    for key in ("pid", "version", "revision", "latest", "source", "trigger", "status", "kind",
                "thread", "turn", "writers", "work", "starts", "visible", "approval", "gravity",
                "layer", "reason", "duration_ms", "removed", "expected", "count", "layers",
                "expanded", "reduced", "restart"):
        if key in row:
            label = "backend" if key == "pid" else key
            fields.append(f"{label}={json.dumps(row[key], ensure_ascii=False, separators=(',', ':'))}")
    return "  ".join(fields)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dir", type=Path, default=Path.home() / "Library/Logs/Junimo")
    parser.add_argument("--limit", type=int, default=40, help="显示最近多少条，0 显示全部")
    parser.add_argument("--motion", action="store_true", help="只看启停、重启和异常")
    parser.add_argument("--pid", type=int, help="按外壳进程过滤")
    args = parser.parse_args()
    lines, states = [], {}
    for row in sorted(entries(args.dir), key=lambda r: r["ms"]):
        if args.pid and args.pid != row.get("shell"):
            continue
        line = describe(row, states)
        if not args.motion or row["event"] in MOTION:
            lines.append(line)
    if not lines:
        parser.exit(1, f"{args.dir} 暂无匹配的圆环记录\n")
    print("\n".join(lines[-max(0, args.limit):]))


if __name__ == "__main__":
    main()
