"""Verify final packaged bytes and run them on the matching native machine."""
import argparse
import hashlib
import json
import platform
from pathlib import Path
import subprocess
import tarfile
import tempfile
import time

SMOKE = Path(__file__).resolve().with_name("smoke.py")



def unpack(archive, dest):
    with tarfile.open(archive) as tar:
        for entry in tar:
            parts = entry.name.split("/")
            if not entry.isfile() or any(p in ("", ".", "..") or ":" in p or "\\" in p for p in parts):
                raise ValueError(entry.name)
            tar.extract(entry, dest)

def verify(record_path):
    record = json.loads(record_path.read_text())
    osname = {"Windows": "windows", "Darwin": "macos"}[platform.system()]
    arch = {"arm64": "aarch64", "aarch64": "aarch64", "amd64": "x86_64", "x86_64": "x86_64"}[platform.machine().lower()]
    if record["target"] != f"{osname}-{arch}":
        raise ValueError("native runner architecture must match the component")
    archive = record_path.parent / record["url"].rsplit("/", 1)[1]
    if archive.stat().st_size != record["bytes"] or hashlib.sha256(archive.read_bytes()).hexdigest() != record["sha256"]:
        raise ValueError("final package digest mismatch")
    with tempfile.TemporaryDirectory() as tmp:
        dest = Path(tmp)
        unpack(archive, dest)
        if record["notarized"] and osname == "macos":
            app = str(dest / "OfficePython.app")
            subprocess.run(["/usr/bin/xattr", "-w", "com.apple.quarantine", f"0081;{int(time.time()):x};MetaWork;", app], check=True)
            subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True)
            subprocess.run(["xcrun", "stapler", "validate", app], check=True)
            subprocess.run(["/usr/sbin/spctl", "--assess", "--type", "execute", "--verbose=2", app], check=True)
        subprocess.run([str(dest / record["executable"]), "-I", "-B", str(SMOKE)], check=True, cwd=dest)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("record", type=Path)
    verify(parser.parse_args().record)
