import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from urllib.request import urlopen
from zipfile import ZipFile


REVISION = "13961544a8352622a6d740254d67efbeba3da14c"
SOURCE_URL = f"https://codeload.github.com/unclebob/agnesse/zip/{REVISION}"
SOURCE_SHA256 = "7f42ebee688e8fe61396c19fee776e3577ce0b153ea8e7ad79ca54c1838c96ae"


def runtime_path():
    default = Path(os.environ.get("LOCALAPPDATA") or os.environ.get("XDG_CACHE_HOME")
                   or Path.home() / ".cache") / "se-snake100"
    return Path(os.environ.get("SE_AGNESSE_CACHE", default)).resolve() / f"agnesse-{REVISION}"


def installed(path):
    return all((path / name).is_file() for name in ("agnesse.jar", "slim/python/slim.py"))


def source_archive():
    with urlopen(SOURCE_URL, timeout=60) as response:
        data = response.read()
    if hashlib.sha256(data).hexdigest() != SOURCE_SHA256:
        raise ValueError("AgNesse 源码 SHA-256 不匹配")
    return data


def build(stage):
    archive = stage / "source.zip"
    archive.write_bytes(source_archive())
    with ZipFile(archive) as source_zip:
        source_zip.extractall(stage)
    source = stage / f"agnesse-{REVISION}"
    if os.name == "nt":
        command = ["cmd.exe", "/d", "/c", "gradlew.bat", "--no-daemon", "standaloneJar"]
    else:
        command = ["sh", "gradlew", "--no-daemon", "standaloneJar"]
    subprocess.run(command, cwd=source, timeout=600, check=True)
    (jar,) = (source / "build/libs").glob("*-standalone.jar")
    runtime = stage / "runtime"
    shutil.copytree(source / "slim/python", runtime / "slim/python")
    shutil.copyfile(jar, runtime / "agnesse.jar")
    return runtime


def install():
    destination = runtime_path()
    if installed(destination):
        return destination
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="agnesse-build-", dir=destination.parent) as directory:
        runtime = build(Path(directory))
        try:
            runtime.rename(destination)
        except OSError:
            if not installed(destination):
                raise
    return destination
