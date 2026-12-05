"""Combine tested per-target records for one build of the desktop app."""
import argparse
import hashlib
import json
import subprocess
import tempfile
from pathlib import Path

TARGETS = ("macos-aarch64", "macos-x86_64", "windows-aarch64", "windows-x86_64")


def combine(directory, release):
    version = json.loads((Path(__file__).resolve().parents[2] / "package.json").read_text())["version"]
    records = []
    for target in TARGETS:
        record = json.loads((directory / f"{target}.json").read_text())
        package = directory / f"office-python-{version}-{target}.tar.gz"
        if record["target"] != target or record["version"] != version or record["url"] != f"https://downloads.metask-ai.com/metawork/v{version}/{package.name}":
            raise ValueError(f"wrong target or app version: {target}")
        if record["bytes"] != package.stat().st_size or hashlib.sha256(package.read_bytes()).hexdigest() != record["sha256"]:
            raise ValueError(f"wrong final archive: {target}")
        if release and target.startswith("macos-") and record["notarized"] is not True:
            raise ValueError(f"release requires notarized component: {target}")
        records.append(record)
    return records


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--release", action="store_true")
    args = parser.parse_args()
    candidate = (json.dumps(combine(args.directory, args.release), indent=2) + "\n").encode()
    if args.release:
        verifier = Path(__file__).with_name("release-manifest.mjs")
        subprocess.run(["node", str(verifier)], input=candidate, check=True)
    with tempfile.TemporaryDirectory(dir=args.output.parent) as tmp:
        staged = Path(tmp) / "manifest.json"
        staged.write_bytes(candidate)
        staged.replace(args.output)
