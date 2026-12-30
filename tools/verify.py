import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import shutil
import sys
import time

from verification_runner import Check, digest, execute, inventory, invoke


def arguments():
    parser = argparse.ArgumentParser(description="按 Git 改动集生成并执行验证计划")
    parser.add_argument("profile", choices=("plan", "edit", "precommit", "run"))
    parser.add_argument("--item", choices=("static", "unit", "agnesse", "fixed"))
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--no-cache", action="store_true")
    changes = parser.add_mutually_exclusive_group()
    changes.add_argument("--path", action="append")
    changes.add_argument("--files-nul", type=Path)
    changes.add_argument("--staged", action="store_true")
    parser.add_argument("--event", choices=("pull_request", "push", "schedule"), default="pull_request")
    parser.add_argument("--check-plan", type=Path)
    parser.add_argument("--timeout", type=float, default=120)
    opts = parser.parse_args()
    if (opts.profile == "run") != bool(opts.item):
        parser.error("run 必须且仅可搭配一个 --item")
    if not math.isfinite(opts.timeout) or opts.timeout <= 0:
        parser.error("超时必须是有限正数")
    return opts


def names(text):
    return text.removesuffix("\0").split("\0") if text else []


def changed(opts, deadline):
    if opts.path:
        return opts.path
    if opts.files_nul:
        return names(opts.files_nul.read_bytes().decode("utf-8"))

    def git(*args):
        return names(invoke(["git", *args], deadline - time.monotonic()))

    others = git("ls-files", "--others", "--exclude-standard", "-z")
    diff = ("diff", "--name-only", "--no-renames", "-z")
    if opts.staged:
        if git(*diff) or others:
            raise ValueError("工作树与暂存区不一致，请先暂存或隔离其他改动")
        return git(*diff, "--cached")
    return git(*diff, "HEAD") + others


def generate(opts, deadline):
    paths = sorted(set(changed(opts, deadline)))
    data = json.dumps({"event": opts.event, "paths": paths}).encode()
    document = json.loads(invoke(["lua", "tools/verification.lua"], deadline - time.monotonic(), data))
    if opts.check_plan:
        expected = json.loads(opts.check_plan.read_text(encoding="utf-8-sig"))
        if json.dumps(expected, sort_keys=True) != json.dumps(document, sort_keys=True):
            raise ValueError("验证计划与原始改动集不匹配")
    return document


def executable(name):
    path = shutil.which(name)
    if not path:
        raise ValueError(f"找不到工具：{name}")
    return Path(path).resolve()


def runtime_inputs():
    from agnesse.install import runtime_path
    runtime = runtime_path()
    java = executable(str(Path(os.environ["JAVA_HOME"]) / "bin/java") if os.getenv("JAVA_HOME") else "java")
    return (runtime / "agnesse.jar", runtime / "slim/python/slim.py", *runtime.rglob("*.py"),
            java, java.parent.parent / "release", executable(os.getenv("SE_AGNESSE_LUA", "lua")))


def selection(document, opts, files):
    required = {item["id"] for item in document["plan"]["items"] if item["required"]}
    if "static" not in required or (opts.item and opts.item not in required):
        raise ValueError("必跑项缺失或指定项不适用")
    active = {opts.item} if opts.item else required.intersection(
        ("static", "unit") if opts.profile == "edit" else ("static", "unit", "agnesse", "fixed"))
    groups = document["files"]
    base = (executable("lua"), Path(sys.executable), Path("tools/verify.py"), Path("tools/verification_runner.py"),
            Path("tools/verification.lua"), Path("tools/ci_scope.lua"), Path("tools/lua_scan.lua"))
    runner = (*base, Path(".busted"), Path("tests/native/helper.lua"), Path("tools/fast_runner.lua"))
    for group in sorted(active):
        if not groups[group]:
            raise ValueError(f"必跑项为空：{group}")
        if group in ("static", "unit"):
            for name, closure in sorted(groups[group].items()):
                command = ("lua", "tools/fast_runner.lua", "--run=fast", "--compact", name)
                if group == "static":
                    yield Check(name, "L0", command, (*runner, *files, Path(name)))
                else:
                    dependencies = tuple(map(Path, closure["paths"]))
                    yield Check(name, "L1", command, (*runner, *dependencies), closure["uncertain"])
            if group == "static" and opts.profile != "edit":
                yield Check("emmy", "L0", ("lua", "tools/cli.lua", "emmylua"),
                            (*base, executable("emmylua_check"), *files))
        else:
            spec = "dst" if group == "fixed" else "agnesse"
            inputs = (*base, Path(f"specs/{spec}/manifest.json"),
                      *(path for path in files if path.as_posix().startswith(
                          ("client/", "server/", "common/", "tests/support/", "tests/agnesse/",
                           f"specs/{spec}/", "tools/agnesse/", "tools/dst.lua"))))
            if group == "agnesse":
                command = (sys.executable, "tools/agnesse/run.py", "run")
                inputs += runtime_inputs()
            else:
                command = ("lua", "tools/dst.lua", "fixed")
            yield Check(group, "L2", command, inputs, groups[group]["uncertain"])


def versions(deadline, files):
    packages = ('print(_VERSION,require("luassert")._VERSION,require("dkjson").version,'
                'require("lfs")._VERSION,require("luacheck")._VERSION)')
    env = {key: value for key, value in os.environ.items()
           if key.startswith(("LUA", "SE_AGNESSE_", "SNAKE_", "EGGY_", "JAVA_", "JDK_", "PYTHON"))}
    return [sys.version, invoke(["lua", "-e", packages], deadline - time.monotonic()), env,
            digest(sorted((str(path), tracked) for path, tracked in files.items()))]


def main():
    opts = arguments()
    start = time.monotonic()
    deadline = start + opts.timeout
    os.environ.update(PYTHONUTF8="1", PYTHONDONTWRITEBYTECODE="1")
    if opts.profile == "plan":
        print(json.dumps(generate(opts, deadline), sort_keys=True))
        return
    files = inventory(deadline)
    snapshot = {path: hashlib.sha256(path.read_bytes()).hexdigest() for path in files}
    document = generate(opts, deadline)
    checks = list(selection(document, opts, files))
    tools = versions(deadline, files)
    planning = time.monotonic() - start
    results = execute(checks, Path(".toolcache/verify"), versions=tools, files=files, snapshot=snapshot,
                      no_cache=opts.no_cache or opts.event != "pull_request", timeout=deadline - time.monotonic())
    if opts.json:
        print(json.dumps({"plan": document["plan"], "planning": planning, "results": results}, sort_keys=True))
    else:
        for result in results:
            print(result["id"], "复用" if result["cached"] else "通过", result["count"], result["seconds"], "秒")
        print(f"{opts.profile}：{len(results)} 项通过，耗时 {time.monotonic() - start:.3f} 秒")


if __name__ == "__main__":
    try:
        main()
    except (KeyError, TypeError, ValueError, OSError) as error:
        sys.exit(f"验证阻断：{error}")
