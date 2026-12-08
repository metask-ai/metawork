"""Exercise the release verifier against valid, independently mutated stores."""
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

from ds_store import DSStore
from mac_alias import Alias, TargetInfo, VolumeInfo

from verify_layout import verify_layout


class LayoutTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.volume = Path(temp.name)
        self.file = self.volume / ".DS_Store"
        background = self.volume / ".background"
        background.mkdir()
        (background / "background.tiff").touch()
        created = datetime(2026, 1, 1, tzinfo=timezone.utc)
        alias = Alias(
            volume=VolumeInfo("Demo", created, b"H+", 0, 0, b"\0\0"),
            target=TargetInfo(0, "background.tiff", 20, 21, created, b"????", b"????",
                              posix_path="/.background/background.tiff"),
        )
        with DSStore.open(str(self.file), "w+") as store:
            store["."]["bwsp"] = {
                "WindowBounds": "{{100, 100000}, {660, 436}}",
                "ViewStyle": "icnv",
                "ShowStatusBar": False,
                "ShowToolbar": False,
            }
            store["."]["icvp"] = {
                "backgroundImageAlias": alias.to_bytes(),
                "iconSize": 128, "textSize": 13, "labelOnBottom": True,
                "arrangeBy": "none", "backgroundType": 2,
            }
            store["Applications"]["Iloc"] = (486, 182)
            store["MetaWork.app"]["Iloc"] = (166, 182)
        self.verify()

    def verify(self):
        verify_layout(self.volume, "MetaWork.app")

    def test_background_alias_outside_background_folder(self):
        with DSStore.open(str(self.file), "r+") as store:
            icons = store["."]["icvp"]
            alias = Alias.from_bytes(icons["backgroundImageAlias"])
            alias.target.posix_path = "/background.tiff"
            icons["backgroundImageAlias"] = alias.to_bytes()
            store["."]["icvp"] = icons
        with self.assertRaisesRegex(ValueError, "background folder"):
            self.verify()

    def test_missing_applications_position(self):
        with DSStore.open(str(self.file), "r") as store:
            others = [e for e in store if (e.filename, e.code) != ("Applications", b"Iloc")]
        with DSStore.open(str(self.file), "w+", initial_entries=others):
            pass
        with self.assertRaisesRegex(KeyError, "Applications"):
            self.verify()

    def test_wrong_window_width_with_intact_positions(self):
        with DSStore.open(str(self.file), "r+") as store:
            window = store["."]["bwsp"]
            window["WindowBounds"] = "{{100, 100000}, {600, 436}}"
            store["."]["bwsp"] = window
        with self.assertRaisesRegex(ValueError, "window origin and size"):
            self.verify()


if __name__ == "__main__":
    unittest.main()
