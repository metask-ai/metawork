"""Verify locked upstream originals and stage the download site's immutable files."""
import argparse
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import tarfile
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[2]
LOCK = ROOT / "build_support/office-python.lock.json"
wheel_path = runpy.run_path(str(ROOT / "src/app/office_wheels.py"))["wheel_path"]


def file_digest(stream):
    sha = hashlib.sha256()
    for block in iter(lambda: stream.read(262144), b""):
        sha.update(block)
    return sha.hexdigest()


def fetch(directory, name, item):
    if Path(name).name != name or not item["url"].startswith("https://"):
        raise ValueError(name)
    path = directory / name

    def verify(candidate):
        with candidate.open("rb") as stream:
            if candidate.stat().st_size != item["bytes"] or file_digest(stream) != item["sha256"]:
                raise ValueError(f"input length or digest mismatch: {name}")

    if path.exists():
        verify(path)
        return
    with tempfile.NamedTemporaryFile(dir=directory, delete=False) as stream:
        partial = Path(stream.name)
    try:
        subprocess.run(["curl", "-fsSL", "--proto", "=https", "--proto-redir", "=https",
                        "--retry", "2", "--max-time", "180", "-o", str(partial), item["url"]], check=True)
        verify(partial)
        os.replace(partial, path)
    finally:
        partial.unlink(missing_ok=True)


def bytecode(name):
    """Bytecode the installer leaves out of the runtime, as its `bytecodeCache` rule."""
    parent, _, base = name.rpartition("/")
    if parent.rpartition("/")[2] != "__pycache__":
        return False
    _, marker, rest = base.rpartition(".pyc.")
    return base.endswith(".pyc") or bool(marker and rest.isdigit() and rest.isascii())


def omitted(name):
    """pip and ensurepip, which the installer leaves out of the runtime, as its `omitted` rule."""
    for launchers in ("python/bin/", "python/Scripts/"):
        if name.startswith(launchers):
            rest = name[len(launchers):]
            return "/" not in rest and rest.startswith("pip")
    parts = name.split("/")[:-1]
    for parent, part in zip([""] + parts, parts):
        if parent == "site-packages" and (part == "pip" or (part.startswith("pip-") and part.endswith(".dist-info"))):
            return True
        if part == "ensurepip" and (parent == "Lib" or parent.startswith("python3")):
            return True
    return False


def inventory(runtimes, wheels, platform, target, python):
    entries = {}
    size = 0
    def add(name, stream, length):
        nonlocal size
        if name in entries:
            raise ValueError(f"duplicate file: {name}")
        entries[name] = file_digest(stream)
        size += length
    with tarfile.open(runtimes / target["runtime"]) as archive:
        for entry in archive:
            if entry.isfile():
                if not entry.name.startswith("python/") or any(p in ("", ".", "..") for p in entry.name.split("/")):
                    raise ValueError(entry.name)
                if bytecode(entry.name) or omitted(entry.name):
                    continue
                with archive.extractfile(entry) as stream:
                    add(entry.name, stream, entry.size)
            elif not (entry.isdir() or entry.issym()):
                raise ValueError(entry.name)
    major_minor = ".".join(python.split(".")[:2])
    site = "python/Lib/site-packages/" if platform.startswith("windows-") else f"python/lib/python{major_minor}/site-packages/"
    for wheel in target["wheels"]:
        with zipfile.ZipFile(wheels / wheel) as archive:
            for entry in archive.infolist():
                name = wheel_path(entry.filename)
                if name and not entry.is_dir():
                    with archive.open(entry) as stream:
                        add(site + name, stream, entry.file_size)
    index = json.dumps(entries, sort_keys=True, separators=(",", ":")).encode()
    return size, hashlib.sha256(index).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="download site root")
    parser.add_argument("--refresh-inventory", action="store_true", help="record inventories after changing pinned upstream inputs")
    args = parser.parse_args()
    lock = json.loads(LOCK.read_text())
    # Generic site paths: the same originals serve any product that pins them.
    runtimes = args.output / "python/cpython"
    wheels = args.output / "python/wheels"
    runtime_names = {target["runtime"] for target in lock["targets"].values()}
    for directory in (runtimes, wheels):
        directory.mkdir(parents=True, exist_ok=True)
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        futures = [pool.submit(fetch, runtimes if name in runtime_names else wheels, name, item)
                   for name, item in lock["inputs"].items()]
        for future in futures:
            future.result()
    for platform, target in lock["targets"].items():
        size, digest = inventory(runtimes, wheels, platform, target, lock["python"])
        if args.refresh_inventory:
            target.update(installedBytes=size, indexSha256=digest)
        elif (target["installedBytes"], target["indexSha256"]) != (size, digest):
            raise ValueError(f"installed inventory mismatch: {platform}")
    if args.refresh_inventory:
        LOCK.write_text(json.dumps(lock, sort_keys=True, indent=2) + "\n")
    print(f"{len(lock['inputs'])} verified upstream files in {runtimes} and {wheels}")


if __name__ == "__main__":
    main()
