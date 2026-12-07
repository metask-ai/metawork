"""Verify Finder's persisted presentation on the final read-only volume."""
import re
import subprocess
import sys
from importlib.metadata import version
from pathlib import Path

from ds_store import DSStore, store as ds_format
from mac_alias import Bookmark
from mac_alias.bookmark import kBookmarkPath, kBookmarkVolumePath

# Finder splits long background bookmarks across pBBk, pBB0, ... . The
# default codec tries to parse the first chunk as a complete bookmark.
ds_format.codecs.pop(b"pBBk", None)


def require(actual, expected, field):
    if actual != expected:
        raise ValueError(f"{field}: expected {expected!r}, found {actual!r}")


def verify_dependencies():
    lock = Path(__file__).with_name("dmg-layout-requirements.lock")
    for pin in lock.read_text().splitlines():
        package, expected = pin.split("==")
        require(version(package), expected, package)


def background_file(records):
    chunks = [records[b"pBBk"]]
    index = 0
    while (key := f"pBB{index}".encode()) in records:
        chunks.append(records[key])
        index += 1
    bookmark = Bookmark.from_bytes(b"".join(chunks))
    original = Path("/", *bookmark[kBookmarkPath])
    relative = original.relative_to(bookmark[kBookmarkVolumePath])
    require(relative.parent, Path(".background"), "background folder")
    return relative


def verify_layout(volume, app_name, screen_height):
    with DSStore.open(str(volume / ".DS_Store"), "r") as store:
        window = store["."]["bwsp"]
        icons = store["."]["icvp"]
        bounds = tuple(map(int, re.findall(r"-?\d+", window["WindowBounds"])))
        # bwsp uses Cocoa's lower-left origin; SDK/Finder bounds use top-left.
        require(bounds, (100, screen_height - 100 - 436, 660, 436), "window origin and size")
        for flag in ("ShowToolbar", "ShowStatusBar"):
            require(window[flag], False, flag)
        require(window.get("ShowPathbar", False), False, "ShowPathbar")
        require(icons["iconSize"], 128, "icon size")
        require(icons["textSize"], 13, "text size")
        require(icons["labelOnBottom"], True, "bottom labels")
        require(icons["arrangeBy"], "none", "arrangement")
        require(icons["backgroundType"], 2, "picture background")
        records = {entry.code: entry.value for entry in store["."]}
        if b"vstl" in records:
            require(records[b"vstl"], b"icnv", "icon view")
        image = volume / background_file(records)
        if not image.is_file() or image.is_symlink() or image.parent.is_symlink():
            raise ValueError("missing regular background image in mounted volume")
        positions = (store[app_name]["Iloc"], store["Applications"]["Iloc"])
        require(positions, ((166, 182), (486, 182)), "app and Applications positions")



if __name__ == "__main__":
    verify_dependencies()
    if sys.argv[1:] != ["--check-dependencies"]:
        height = subprocess.check_output([
            "/usr/bin/osascript", "-l", "JavaScript", "-e",
            'ObjC.import("AppKit"); $.NSScreen.screens.firstObject.frame.size.height',
        ], text=True)
        verify_layout(Path(sys.argv[1]), sys.argv[2], int(height))
