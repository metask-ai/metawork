"""Install verified wheel contents in a private staging generation, without pip."""
import hashlib
import json
import shutil
import sys
import zipfile
from pathlib import Path


def wheel_path(name):
    parts = name.rstrip("/").split("/")
    if any(p in ("", ".", "..") or ":" in p or "\\" in p for p in parts):
        raise ValueError("invalid wheel member")
    if parts[0].endswith(".data"):
        if len(parts) >= 3 and parts[1] == "scripts":
            return None
        if len(parts) < 3 or parts[1] not in ("purelib", "platlib"):
            raise ValueError("unsupported wheel scheme")
        parts = parts[2:]
    return "/".join(parts)


def assemble(payload, site, wheels, limit):
    site = payload / site
    remaining = limit
    for wheel in wheels:
        with zipfile.ZipFile(wheel) as archive:
            for entry in archive.infolist():
                path = wheel_path(entry.filename)
                if entry.is_dir() or path is None:
                    continue
                remaining -= entry.file_size
                if remaining < 0:
                    raise ValueError("wheel installation exceeds locked size")
                dest = site / path
                dest.parent.mkdir(parents=True, exist_ok=True)
                with archive.open(entry) as src, dest.open("xb") as out:
                    shutil.copyfileobj(src, out)
    inventory = {}
    for path in payload.rglob("*"):
        if path.is_file():
            with path.open("rb") as src:
                inventory[path.relative_to(payload).as_posix()] = hashlib.file_digest(src, "sha256").hexdigest()
    (payload / "inventory.json").write_bytes(json.dumps(inventory, sort_keys=True, separators=(",", ":")).encode())


if __name__ == "__main__":
    assemble(Path(sys.argv[1]), sys.argv[2], sys.argv[4:], int(sys.argv[3]))
