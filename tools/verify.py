import argparse
import json
import math
import os
from pathlib import Path
import shutil
import sys
import time

if __package__:
    from .verification_runner import Check, digest, execute, inventory, invoke, snapshot_inputs
else:
    from verification_runner import Check, digest, execute, inventory, invoke, snapshot_inputs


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
    if text and not text.endswith("\0"):
        raise ValueError("改动清单缺少末尾 NUL")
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


def validate(document, paths, root=Path(".")):
    plan = document["plan"]
    items = plan["items"]
    identifiers = {"static", "unit", "agnesse", "fixed", "integration", "dst", "load", "transport",
                   "mutation", "tla", "quick", "core", "matrix", "pointer"}
    if (plan["version"] != 1 or plan["paths"] != paths or len(items) != len(identifiers)
            or {item["id"] for item in items} != identifiers or not document["versions"]):
        raise ValueError("计划版本、输入或检查清单不完整")
    for item in items:
        if type(item["required"]) is not bool or not item["reason"].strip():
            raise ValueError("检查缺少必跑决定或理由")
    required = {item["id"] for item in items if item["required"]}
    if "static" not in required:
        raise ValueError("缺少静态止损")
    for profile, layers in (("edit", {"L0", "L1"}), ("precommit", {"L0", "L1", "L2"})):
        checks = {item["id"] for item in items if item["required"] and item["layer"] in layers}
        if profile == "precommit":
            checks.add("emmy")
        if checks != set(plan["profiles"][profile]):
            raise ValueError(f"档位与计划不一致：{profile}")
    for group in required.intersection(("static", "unit", "integration", "transport", "agnesse", "fixed")):
        entries = document["files"][group]
        targets = entries
        if group in ("agnesse", "fixed"):
            if type(entries["cases"]) is not int or entries["cases"] <= 0:
                raise ValueError(f"规格清单为空：{group}")
            targets = entries["paths"]
        if not targets or not all((root / name).is_file() for name in targets):
            raise ValueError(f"必跑文件缺失：{group}")


def parse_plan(event, paths, *, root=None, timeout=60, deadline=None):
    paths = sorted(set(paths))
    request = {"event": event, "paths": paths}
    if root is not None:
        request["root"] = root.as_posix() if hasattr(root, "as_posix") else str(root)
    limit = deadline - time.monotonic() if deadline is not None else timeout
    document = json.loads(invoke(["lua", "tools/verification.lua"], limit, json.dumps(request).encode()))
    validate(document, paths, root if root is not None else Path("."))
    if document["plan"].get("cold") is not (event != "pull_request"):
        raise ValueError("冷跑策略不一致")
    return document


def generate(opts, deadline):
    paths = sorted(set(changed(opts, deadline)))
    document = parse_plan(opts.event, paths, deadline=deadline)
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
    profiles = document["plan"]["profiles"]
    if opts.item:
        if opts.item not in profiles["precommit"]:
            raise ValueError("指定项不适用")
        active = [opts.item, "emmy"] if opts.item == "static" else [opts.item]
    else:
        active = profiles[opts.profile]
    groups = document["files"]
    base = (executable("lua"), Path(sys.executable), Path("tools/verify.py"), Path("tools/verification_runner.py"),
            Path("tools/verification.lua"), Path("tools/ci_scope.lua"), Path("tools/lua_scan.lua"),
            Path("tools/sha256.lua"))
    runner = (*base, Path(".busted"), Path("tests/native/helper.lua"), Path("tools/fast_runner.lua"))
    for group in active:
        if group == "emmy":
            yield Check("emmy", "L0", ("lua", "tools/cli.lua", "emmylua"),
                        (*base, executable("emmylua_check"), *files))
            continue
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
        else:
            inputs = (*base, *map(Path, groups[group]["paths"]))
            if group == "agnesse":
                command = (sys.executable, "tools/agnesse/run.py", "run")
                inputs += (*runtime_inputs(), *(path for path in files if path.as_posix().startswith(
                    ("tools/agnesse/", "specs/agnesse/", "tests/agnesse/"))))
            else:
                command = ("lua", "tools/dst.lua", "fixed")
            yield Check(group, "L2", command, inputs, groups[group]["uncertain"], groups[group]["cases"])


def versions(document):
    env = {key: value for key, value in os.environ.items()
           if key.startswith(("LUA", "SE_AGNESSE_", "SNAKE_", "EGGY_", "JAVA_", "JDK_", "PYTHON"))}
    return [sys.version, document["versions"], env]


def main():
    opts = arguments()
    start = time.monotonic()
    deadline = start + opts.timeout
    os.environ.update(PYTHONUTF8="1", PYTHONDONTWRITEBYTECODE="1")
    if opts.profile == "plan":
        print(json.dumps(generate(opts, deadline), sort_keys=True))
        return
    files = inventory(deadline)
    snapshot = snapshot_inputs(files)
    document = generate(opts, deadline)
    checks = list(selection(document, opts, files))
    tools = versions(document)
    planning = time.monotonic() - start
    results = execute(checks, Path(".toolcache/verify"), versions=tools, files=files, snapshot=snapshot,
                      no_cache=opts.no_cache or document["plan"]["cold"], timeout=deadline - time.monotonic())
    if opts.json:
        print(json.dumps({"plan": document["plan"], "plan_digest": digest(document), "profile": opts.profile,
                          "item": opts.item, "planning": planning, "results": results}, sort_keys=True))
    else:
        for result in results:
            print(result["id"], "复用" if result["cached"] else "通过", result["count"], result["seconds"], "秒")
        print(f"{opts.profile}：{len(results)} 项通过，耗时 {time.monotonic() - start:.3f} 秒")


if __name__ == "__main__":
    try:
        main()
    except (KeyError, TypeError, ValueError, OSError) as error:
        sys.exit(f"验证阻断：{error}")
