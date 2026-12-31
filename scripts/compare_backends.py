"""在本机交替测两个独立后端，只保存数值，不保存会话或账户信息。"""
import argparse
import http.client
import json
import os
from pathlib import Path
import socket
from statistics import median
import subprocess
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / ".build/direct"


def snapshot(pid, include_exited=True):
    table = subprocess.check_output(
        ["ps", "-Saxo" if include_exited else "-axo", "pid=,ppid=,time=,rss=,comm="], text=True)
    sample = {}
    for line in table.splitlines():
        fields = line.split(None, 4)
        if len(fields) != 5:
            continue
        key, parent, cpu, rss, exe = fields
        if int(key) != pid and (int(parent) != pid or Path(exe).name != "codex"):
            continue
        seconds = 0
        for part in cpu.split(":"):
            seconds = seconds * 60 + float(part)
        sample[int(key)] = (seconds, int(rss) / 1024)
    if pid not in sample:
        raise RuntimeError("后端在采样期间退出")
    return sample


def run(backend, duration):
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    instance = str(uuid.uuid4())
    client = http.client.HTTPConnection("127.0.0.1", port, timeout=3)

    def get(route, payload=None):
        headers = {"X-Junimo-Instance-ID": instance, "Content-Type": "application/json"}
        client.request("GET" if payload is None else "POST", route,
                       None if payload is None else json.dumps(payload), headers)
        response = client.getresponse()
        if response.status != 200 or response.getheader("X-Junimo-Instance-ID") != instance:
            raise RuntimeError("本机接口或启动实例不匹配")
        return json.loads(response.read())

    with tempfile.TemporaryDirectory() as directory:
        binary = BUILD / f"junimo-{backend}"
        env = dict(os.environ, JUNIMO_DATA_DIR=directory, JUNIMO_INSTANCE_ID=instance,
                   JUNIMO_BACKEND_PORT=str(port))
        process = subprocess.Popen([binary], env=env)
        try:
            for _ in range(200):
                time.sleep(.1)
                if process.poll() is not None:
                    raise RuntimeError("后端启动失败")
                try:
                    state = get("/state")
                except ConnectionRefusedError:
                    client.close()
                    continue
                if all(state[key]["status"] == "available" for key in ("codex", "activity")):
                    break
            else:
                raise RuntimeError("请前台打开已登录的 Codex 或 ChatGPT 桌面端")
            # 等待初次加载，采样期间只保留正常刷新。每轮覆盖至少一次额度查询。
            time.sleep(5)
            # 进程可以短时存在。macOS ps -S 将已回收子进程 CPU 计入父进程，
            # 另采两次不带 -S 的父进程时间来分离后端自身开销。
            own_start = snapshot(process.pid, False)[process.pid][0]
            samples = []
            start = time.monotonic()
            for i in range(duration + 1):
                time.sleep(max(0, start + i - time.monotonic()))
                samples.append(snapshot(process.pid))
            elapsed = time.monotonic() - start
            own_end = snapshot(process.pid, False)[process.pid][0]
            if not all(get("/state")[k]["status"] == "available" for k in ("codex", "activity")):
                raise RuntimeError("采样结束时额度或活动不可用")
            result = {"binary_mib": binary.stat().st_size / 1048576}
            def total_cpu(sample):
                return sum(seconds for seconds, _ in sample.values())

            child_rss = [sum(v[1] for pid, v in s.items() if pid != process.pid) for s in samples]
            result["backend_cpu_pct"] = (own_end - own_start) * 100 / elapsed
            result["total_cpu_pct"] = (total_cpu(samples[-1]) - total_cpu(samples[0])) * 100 / elapsed
            result["codex_cpu_pct"] = max(0, result["total_cpu_pct"] - result["backend_cpu_pct"])
            result["backend_rss_mib"] = median(s[process.pid][1] for s in samples)
            result["codex_rss_mib"] = median(child_rss)
            result["child_sample_fraction"] = sum(v > 0 for v in child_rss) / len(samples)
            result["child_max_sampled_mib"] = max(child_rss)
            result["total_rss_mib"] = median(sum(v[1] for v in s.values()) for s in samples)
            config = get("/app-shortcuts")
            request = dict(revision=config["revision"], visibleCount=1, direction=1, activeId="")
            timings = []
            for _ in range(110):
                begin = time.perf_counter_ns()
                selected = get("/app-shortcuts/selection", request)
                timings.append((time.perf_counter_ns() - begin) / 1e6)
                if selected["item"] != config["items"][0]:
                    raise RuntimeError("切换目标不一致")
            result["selection_p95_ms"] = sorted(timings[10:])[94]
            return result
        finally:
            client.close()
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=8)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--seconds", type=int, default=36)
    parser.add_argument("--rounds", type=int, default=2)
    args = parser.parse_args()
    if args.seconds < 31 or args.rounds < 1:
        parser.error("每轮至少 31 秒，至少一轮")
    codex = os.environ.get("JUNIMO_CODEX_EXECUTABLE") or "codex"
    version = subprocess.check_output([codex, "--version"], text=True, timeout=5).strip()
    report = {"seconds": args.seconds, "scope": "backend and direct Codex children, excluding shared daemon", "codex": version, "go": [], "rust": []}
    for i in range(args.rounds):
        for name in (("go", "rust") if i % 2 == 0 else ("rust", "go")):
            result = run(name, args.seconds)
            print(name, {k: round(v, 3) for k, v in result.items()}, flush=True)
            report[name].append(result)
    report["median"] = {name: {key: median(r[key] for r in report[name])
                                for key in report[name][0]} for name in ("go", "rust")}
    path = ROOT / ".build/backend-comparison.json"
    path.write_text(json.dumps(report, indent=2) + "\n")
    print(path)
