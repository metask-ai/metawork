"""Install verified wheel contents in a private staging generation, without pip.

Exit status names what went wrong, for the caller's failure reason:
10 the archive is invalid, 11 the disk is full, 12 storage failed.
"""
import errno
import hashlib
import json
import shutil
import stat
import sys
import zipfile
import zlib
from pathlib import Path

INVALID_ARCHIVE, NO_SPACE, STORAGE = 10, 11, 12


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


def regular_member(entry):
    """A link stored in a wheel would be written as a file holding its target."""
    kind = stat.S_IFMT(entry.external_attr >> 16)
    if kind not in (0, stat.S_IFREG):
        raise ValueError("wheel member is not a regular file")


def assemble(payload, site, wheels, limit):
    site = payload / site
    remaining = limit
    for wheel in wheels:
        with zipfile.ZipFile(wheel) as archive:
            for entry in archive.infolist():
                path = wheel_path(entry.filename)
                if entry.is_dir() or path is None:
                    continue
                regular_member(entry)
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


def main(argv):
    try:
        assemble(Path(argv[1]), argv[2], argv[4:], int(argv[3]))
    except (ValueError, KeyError, EOFError, NotImplementedError, zipfile.BadZipFile, zlib.error, FileExistsError) as error:
        print(f"invalid archive: {error}", file=sys.stderr)
        return INVALID_ARCHIVE
    except OSError as error:
        print(f"storage: {error}", file=sys.stderr)
        full = (errno.ENOSPC, getattr(errno, "EDQUOT", errno.ENOSPC))
        return NO_SPACE if error.errno in full else STORAGE
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
