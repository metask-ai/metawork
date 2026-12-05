"""Assemble one offline Office Python package from the repository's exact inputs."""
import argparse
import concurrent.futures
import gzip
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tarfile
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[2]
LOCK = json.loads((ROOT / "build_support/office-python.lock.json").read_text())


def digest(path):
    sha = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            sha.update(chunk)
    return sha.hexdigest()


def fetch(name, cache):
    item = LOCK["inputs"][name]
    path = cache / name
    if not path.exists():
        with tempfile.NamedTemporaryFile(dir=cache, delete=False) as tmp:
            partial = Path(tmp.name)
        try:
            subprocess.run(["curl", "--fail", "--location", "--silent", "--show-error",
                            "--connect-timeout", "12", "--max-time", "120", "--retry", "3", "--retry-all-errors", "--output", str(partial), item["url"]], check=True)
            if partial.stat().st_size != item["bytes"] or digest(partial) != item["sha256"]:
                raise ValueError(f"download integrity: {name}")
            partial.replace(path)
        finally:
            partial.unlink(missing_ok=True)
    if path.stat().st_size != item["bytes"] or digest(path) != item["sha256"]:
        raise ValueError(f"cached input integrity: {name}")
    return path


def checked_parts(name):
    parts = name.rstrip("/").split("/")
    if any(p in ("", ".", "..") or "\\" in p or ":" in p for p in parts):
        raise ValueError(f"invalid archive path: {name}")
    return parts


def assemble(target, cache, stage):
    spec = LOCK["targets"][target]
    names = [spec["runtime"], *spec["wheels"]]
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        list(pool.map(lambda name: fetch(name, cache), names))
    mac = target.startswith("macos-")
    home = stage / ("OfficePython.app/Contents" if mac else "python")
    libs = home / ("lib/python3.13/site-packages" if mac else "Lib/site-packages")
    exe = home / ("MacOS/python3.13" if mac else "python.exe")
    with tarfile.open(cache / spec["runtime"]) as archive:
        for entry in archive:
            root, *parts = checked_parts(entry.name)
            if root != "python":
                raise ValueError(entry.name)
            if not parts or entry.isdir() or entry.issym():
                continue  # Only the canonical executable is exposed.
            if not entry.isfile():
                raise ValueError(entry.name)
            if mac and parts[0] == "bin":
                if parts != ["bin", "python3.13"]:
                    continue
                path = exe
            else:
                path = home.joinpath(*parts)
            if path.suffix == ".pdb":
                continue
            path.parent.mkdir(parents=True, exist_ok=True)
            with archive.extractfile(entry) as src, path.open("xb") as dest:
                shutil.copyfileobj(src, dest)
    exe.chmod(0o755)
    for name in spec["wheels"]:
        with zipfile.ZipFile(cache / name) as wheel:
            for entry in wheel.infolist():
                parts = checked_parts(entry.filename)
                if entry.is_dir():
                    continue
                if parts[0].endswith(".data"):
                    if len(parts) >= 3 and parts[1] == "scripts":
                        continue  # The component exposes libraries and the interpreter only.
                    if len(parts) < 3 or parts[1] not in ("purelib", "platlib"):
                        raise ValueError(f"unsupported wheel scheme: {entry.filename}")
                    parts = parts[2:]
                path = libs.joinpath(*parts)
                path.parent.mkdir(parents=True, exist_ok=True)
                with wheel.open(entry) as src, path.open("xb") as dest:
                    shutil.copyfileobj(src, dest)
    if mac:
        (home / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleExecutable": exe.name, "CFBundleIdentifier": "com.metask.metawork.office-python",
            "CFBundleName": "Office Python", "CFBundlePackageType": "APPL",
            "CFBundleVersion": LOCK["python"], "CFBundleShortVersionString": LOCK["python"],
            "LSBackgroundOnly": True,
        }))
    return exe


def pack(stage, output):
    total = 0
    with output.open("wb") as raw, gzip.GzipFile(filename="", mode="wb", fileobj=raw, mtime=0, compresslevel=6) as compressed:
        with tarfile.open(fileobj=compressed, mode="w|", format=tarfile.USTAR_FORMAT) as tar:
            for path in sorted(stage.rglob("*")):
                if path.is_dir():
                    continue
                if path.is_symlink():
                    raise ValueError(f"unexpected link: {path}")
                info = tarfile.TarInfo(path.relative_to(stage).as_posix())
                info.size = path.stat().st_size
                info.mode = 0o755 if info.name.endswith(("/MacOS/python3.13", ".exe")) else 0o644
                with path.open("rb") as src:
                    tar.addfile(info, src)
                total += info.size
    return total



def write_package(stage, output, version, target, exe, notarized):
    package = output / f"office-python-{version}-{target}.tar.gz"
    inventory = {p.relative_to(stage).as_posix(): digest(p) for p in sorted(stage.rglob("*")) if p.is_file()}
    index = stage / "inventory.json"
    index.write_bytes(json.dumps(inventory, separators=(",", ":"), sort_keys=True).encode())
    total = pack(stage, package)
    record = dict(version=version, python=LOCK["python"], target=target, layout=1,
                  bytes=package.stat().st_size, installedBytes=total, sha256=digest(package),
                  executable=exe.relative_to(stage).as_posix(),
                  url=f"https://downloads.metask-ai.com/metawork/v{version}/{package.name}",
                  indexSha256=digest(index), notarized=notarized)
    (output / f"{target}.json").write_text(json.dumps(record, indent=2) + "\n")
    print(json.dumps(record))

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target", choices=LOCK["targets"], required=True)
    parser.add_argument("--cache", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    args.cache.mkdir(parents=True, exist_ok=True)
    args.output.mkdir(parents=True, exist_ok=True)
    version = json.loads((ROOT / "package.json").read_text())["version"]
    with tempfile.TemporaryDirectory(dir=args.output) as tmp:
        stage = Path(tmp)
        exe = assemble(args.target, args.cache, stage)
        write_package(stage, args.output, version, args.target, exe, False)



if __name__ == "__main__":
    main()
