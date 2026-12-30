import argparse
import json
import math
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import time


def summarize(samples):
    times = sorted(sample["seconds"] for sample in samples)
    maximum, name = max((duration, name) for sample in samples for name, duration in sample["items"].items())
    return {"n": len(times), "p50": times[math.ceil(len(times) * .5) - 1],
            "p95": times[math.ceil(len(times) * .95) - 1], "slowest": name, "max": maximum}


def successes(output):
    results = re.findall(r"(\d+) success(?:es)? / (\d+) failures? / (\d+) errors? / (\d+) pending", output)
    if not results or results[-1][1:] != ("0", "0", "0") or not int(results[-1][0]):
        raise ValueError("双运行器未全绿：" + output[-1600:])
    return int(results[-1][0])


def run(*command):
    result = subprocess.run([shutil.which(command[0]) or command[0], *command[1:]],
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            encoding="utf-8", errors="replace", timeout=900)
    if result.returncode:
        raise RuntimeError(f"{command}: {result.returncode}\n{result.stdout[-2000:]}")
    return result.stdout.strip()


def environment():
    return {"system": platform.platform(), "cpu": platform.processor(), "threads": os.cpu_count(),
            "revision": run("git", "rev-parse", "HEAD"), "python": platform.python_version(),
            "lua": run("lua", "-v"), "busted": run("busted", "--version"),
            "emmy": run("emmylua_check", "--version"), "java_home": os.getenv("JAVA_HOME")}


def measure(profile, cold, paths):
    started = time.perf_counter()
    if profile == "dual":
        count = successes(run("lua", "tools/cli.lua", "test", "full", "--no-cache", "--compact"))
        middle = time.perf_counter()
        if successes(run("busted", "--run=full")) != count:
            raise ValueError("双运行器用例数不一致")
        result = {"count": count, "items": {"full": middle - started, "busted": time.perf_counter() - middle}}
    else:
        command = [sys.executable, "tools/verify.py", profile, "--json", *paths]
        if cold:
            command.append("--no-cache")
        report = json.loads(run(*command))
        result = {"items": {entry["id"]: entry["seconds"] for entry in report["results"]}}
        result["items"]["planning"] = report["planning"]
    result["seconds"] = round(time.perf_counter() - started, 3)
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("profile", choices=("edit", "precommit", "dual"))
    parser.add_argument("--samples", type=int, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--path", action="append", default=[])
    args = parser.parse_args()
    if args.samples < 1 or (args.profile != "dual" and not args.path):
        parser.error("需要正样本数，快速档需要固定 --path")
    paths = [part for path in args.path for part in ("--path", path)]
    report = {"environment": environment(), "profile": args.profile, "paths": args.path, "samples": {}}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    for mode in ("cold", "hot"):
        if mode == "hot" and args.profile != "dual":
            measure(args.profile, False, paths)
        samples = report["samples"][mode] = []
        for _ in range(args.samples):
            samples.append(measure(args.profile, mode == "cold", paths))
            report[mode] = summarize(samples)
            args.output.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
            print(mode, report[mode], flush=True)


if __name__ == "__main__":
    main()
