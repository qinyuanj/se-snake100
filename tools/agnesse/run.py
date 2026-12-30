import argparse
import json
from pathlib import Path
import subprocess
import sys

from capabilities import capabilities
from install import REVISION, install
from mutation import mutate
from results import page_records
from suite import REPO, business_run, check, verify_business


def main():
    parser = argparse.ArgumentParser(description="独立运行 AgNesse 业务规格")
    parser.add_argument("command", choices=("install", "check", "run", "capabilities", "mutate"))
    parser.add_argument("--out", type=Path, help="保存原始 AgNesse JSON 与运行日志")
    args = parser.parse_args()
    try:
        if args.command == "install":
            print(f"AgNesse {REVISION}：{install()}")
        elif args.command == "check":
            _, expected = check()
            print(f"AgNesse 规格守卫：{len(expected)} 页")
        elif args.command == "capabilities":
            capabilities(args.out)
        elif args.command == "mutate":
            mutate(args.out)
        else:
            execution, expected = business_run(REPO, args.out)
            assertions = verify_business(execution, expected)
            print("AgNesse 逐项明细：" + json.dumps(page_records(execution), ensure_ascii=False, sort_keys=True))
            print(f"AgNesse 业务规格：{len(expected)} 页通过，{assertions} 个断言（不计入 Lua 用例）")
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        print(f"AgNesse {args.command} 失败：{error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
