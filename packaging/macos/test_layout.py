"""Exercise the release verifier against valid, independently mutated stores."""
import tempfile
import unittest
from pathlib import Path

from ds_store import DSStore
from mac_alias import Bookmark
from mac_alias.bookmark import kBookmarkPath, kBookmarkVolumePath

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
        bookmark = Bookmark()
        bookmark[kBookmarkPath] = ["Volumes", "Demo", ".background", "background.tiff"]
        bookmark[kBookmarkVolumePath] = "/Volumes/Demo"
        data = bookmark.to_bytes()
        with DSStore.open(str(self.file), "w+") as store:
            store["."]["pBBk"] = ("blob", data[:100])
            store["."]["pBB0"] = ("blob", data[100:])
            store["."]["bwsp"] = {
                "WindowBounds": "{{100, 446}, {660, 436}}",
                "ShowStatusBar": False,
                "ShowToolbar": False,
            }
            store["."]["icvp"] = {
                "iconSize": 128, "textSize": 13, "labelOnBottom": True,
                "arrangeBy": "none", "backgroundType": 2,
            }
            store["Applications"]["Iloc"] = (486, 182)
            store["MetaWork.app"]["Iloc"] = (166, 182)
        self.verify()

    def verify(self):
        verify_layout(self.volume, "MetaWork.app", 982)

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
            window["WindowBounds"] = "{{100, 446}, {600, 436}}"
            store["."]["bwsp"] = window
        with self.assertRaisesRegex(ValueError, "window origin and size"):
            self.verify()


if __name__ == "__main__":
    unittest.main()
