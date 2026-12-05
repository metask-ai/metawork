"""Run with the component interpreter (-I -B), from an unrelated directory."""
from pathlib import Path
from tempfile import TemporaryDirectory

import docx
import pptx
import openpyxl
from lxml import etree
from PIL import Image, _imaging


def roundtrip(root):
    w = root / "sample.docx"
    d = docx.Document()
    d.add_paragraph("first")
    d.save(w)
    d = docx.Document(w)
    d.add_paragraph("second")
    d.save(w)
    assert [p.text for p in docx.Document(w).paragraphs] == ["first", "second"]
    s = root / "sample.pptx"
    p = pptx.Presentation()
    p.slides.add_slide(p.slide_layouts[0]).shapes.title.text = "first"
    p.save(s)
    p = pptx.Presentation(s)
    p.slides[0].shapes.title.text = "second"
    p.save(s)
    assert pptx.Presentation(s).slides[0].shapes.title.text == "second"
    x = root / "sample.xlsx"
    b = openpyxl.Workbook()
    b.active["B4"] = "first"
    b.save(x)
    b = openpyxl.load_workbook(x)
    b.active["B4"] = "second"
    b.save(x)
    assert openpyxl.load_workbook(x).active["B4"].value == "second"
    assert etree.fromstring(b"<ok/>").tag == "ok"
    Image.new("RGB", (2, 2)).save(root / "image.png")
    assert Image.open(root / "image.png").size == (2, 2)


if __name__ == "__main__":
    import platform
    import sys
    with TemporaryDirectory() as tmp:
        roundtrip(Path(tmp))
    print(platform.machine(), sys.version, etree.__file__, _imaging.__file__)
