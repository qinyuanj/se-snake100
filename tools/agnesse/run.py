import argparse
from urllib.error import URLError
import subprocess
import sys

from install import REVISION, install


def main():
    parser = argparse.ArgumentParser(description="独立运行 AgNesse 业务规格")
    parser.add_argument("command", choices=("install",))
    parser.parse_args()
    try:
        print(f"AgNesse {REVISION}：{install()}")
    except (OSError, ValueError, URLError, subprocess.SubprocessError) as error:
        print(f"AgNesse 安装失败：{error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
