"""Verify Finder's persisted presentation on the final read-only volume."""
import re
import sys
from importlib.metadata import version
from pathlib import Path

from ds_store import DSStore
from mac_alias import Alias


def require(actual, expected, field):
    if actual != expected:
        raise ValueError(f"{field}: expected {expected!r}, found {actual!r}")


def verify_dependencies():
    lock = Path(__file__).with_name("dmg-layout-requirements.lock")
    for pin in lock.read_text().splitlines():
        package, expected = pin.split("==")
        require(version(package), expected, package)


def background_file(icons):
    alias = Alias.from_bytes(icons["backgroundImageAlias"])
    relative = Path(alias.target.posix_path).relative_to("/")
    require(relative.parent, Path(".background"), "background folder")
    return relative


def verify_layout(volume, app_name):
    with DSStore.open(str(volume / ".DS_Store"), "r") as store:
        window = store["."]["bwsp"]
        icons = store["."]["icvp"]
        bounds = tuple(map(int, re.findall(r"-?\d+", window["WindowBounds"])))
        # Finder clamps the SDK's off-screen origin to the visible desktop.
        require(bounds, (100, 100000, 660, 436), "window origin and size")
        for flag in ("ShowToolbar", "ShowStatusBar"):
            require(window[flag], False, flag)
        require(window.get("ShowPathbar", False), False, "ShowPathbar")
        require(icons["iconSize"], 128, "icon size")
        require(icons["textSize"], 13, "text size")
        require(icons["labelOnBottom"], True, "bottom labels")
        require(icons["arrangeBy"], "none", "arrangement")
        require(icons["backgroundType"], 2, "picture background")
        require(window["ViewStyle"], "icnv", "icon view")
        image = volume / background_file(icons)
        if not image.is_file() or image.is_symlink() or image.parent.is_symlink():
            raise ValueError("missing regular background image in mounted volume")
        positions = (store[app_name]["Iloc"], store["Applications"]["Iloc"])
        require(positions, ((166, 182), (486, 182)), "app and Applications positions")


if __name__ == "__main__":
    verify_dependencies()
    if sys.argv[1:] != ["--check-dependencies"]:
        verify_layout(Path(sys.argv[1]), sys.argv[2])
