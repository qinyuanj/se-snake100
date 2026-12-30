import os
from pathlib import Path
import sys

import fixtures
from bridge import Worker


def main():
    sys.path.insert(0, str(Path(os.environ["SE_AGNESSE_RUNTIME"]) / "slim/python"))
    import slim

    with Worker() as worker:
        fixtures.worker = worker
        return slim.main()


if __name__ == "__main__":
    raise SystemExit(main())
