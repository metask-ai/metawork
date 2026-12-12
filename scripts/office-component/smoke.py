"""Run with the component interpreter (-I, with or without -B), from an unrelated directory.

Each format is created, modified and reopened with the locked libraries:
docx paragraphs, a table and pictures; pptx pictures through Pillow and a
table; xlsx formulas and a chart from openpyxl, and a workbook with a chart
and rich text from XlsxWriter that openpyxl then edits. Prints the versions
loaded and any warning the libraries raised.
"""
import hashlib
import importlib.metadata
import io
import sys
import warnings
import zipfile
from pathlib import Path
from tempfile import TemporaryDirectory

import docx
import openpyxl
import pptx
import xlsxwriter
from docx.shared import Inches
from lxml import etree
from openpyxl.cell.rich_text import CellRichText
from openpyxl.chart import BarChart, Reference
from openpyxl.xml import DEFUSEDXML, LXML
from PIL import Image, ImageDraw, _imaging
from pptx.util import Inches as PptInches

DISTRIBUTIONS = ("python-docx", "python-pptx", "openpyxl", "XlsxWriter", "lxml", "pillow",
                 "typing_extensions", "et_xmlfile", "defusedxml")


def picture(root, name, size, colour, fmt):
    path = root / name
    image = Image.new("RGB", size, "white")
    ImageDraw.Draw(image).rectangle([4, 4, size[0] - 5, size[1] - 5], outline=colour, width=6)
    image.save(path, fmt, dpi=(144, 144))
    with Image.open(path) as check:
        assert check.size == size and check.format == fmt, check
    return path


def digest(data):
    return hashlib.sha256(data).hexdigest()


def parts(path, prefix):
    with zipfile.ZipFile(path) as archive:
        assert archive.testzip() is None
        return sorted(n for n in archive.namelist() if n.startswith(prefix))


def check_docx(root, png, jpeg):
    path = root / "sample.docx"
    d = docx.Document()
    d.add_heading("Report", level=1)
    d.add_paragraph("first")
    table = d.add_table(rows=2, cols=2)
    table.cell(0, 0).text = "name"
    table.cell(1, 1).text = "1"
    d.add_picture(str(png), width=Inches(1.5))
    d.save(path)

    d = docx.Document(path)
    assert [p.text for p in d.paragraphs if p.text] == ["Report", "first"]
    d.add_paragraph("second")
    d.tables[0].cell(1, 1).text = "2"
    d.tables[0].add_row().cells[0].text = "added"
    d.add_picture(str(jpeg), width=Inches(1))
    d.save(path)

    d = docx.Document(path)
    assert [p.text for p in d.paragraphs if p.text] == ["Report", "first", "second"]
    assert [[c.text for c in r.cells] for r in d.tables[0].rows] == [["name", ""], ["", "2"], ["added", ""]]
    blobs = sorted(digest(d.part.related_parts[s._inline.graphic.graphicData.pic.blipFill.blip.embed].blob)
                   for s in d.inline_shapes)
    assert blobs == sorted([digest(png.read_bytes()), digest(jpeg.read_bytes())]), blobs
    return f"docx: {len(d.paragraphs)} paragraphs, {len(d.tables[0].rows)} table rows, {len(d.inline_shapes)} pictures"


def check_pptx(root, png, jpeg):
    path = root / "sample.pptx"
    p = pptx.Presentation()
    slide = p.slides.add_slide(p.slide_layouts[5])
    slide.shapes.title.text = "first"
    slide.shapes.add_picture(str(png), PptInches(1), PptInches(1.5))
    table = slide.shapes.add_table(2, 3, PptInches(4), PptInches(1.5), PptInches(4), PptInches(1)).table
    table.cell(0, 0).text = "quarter"
    table.cell(1, 2).text = "10"
    p.save(path)

    p = pptx.Presentation(path)
    slide = p.slides[0]
    slide.shapes.title.text = "second"
    tables = [s for s in slide.shapes if s.has_table]
    tables[0].table.cell(1, 2).text = "12"
    slide.shapes.add_picture(io.BytesIO(jpeg.read_bytes()), PptInches(1), PptInches(4), height=PptInches(1))
    extra = p.slides.add_slide(p.slide_layouts[6])
    extra.shapes.add_picture(str(png), 0, 0)
    p.save(path)

    p = pptx.Presentation(path)
    slide = p.slides[0]
    assert slide.shapes.title.text == "second"
    table = [s for s in slide.shapes if s.has_table][0].table
    assert [[c.text for c in r.cells] for r in table.rows] == [["quarter", "", ""], ["", "", "12"]]
    pictures = [s for s in slide.shapes if s.shape_type == pptx.enum.shapes.MSO_SHAPE_TYPE.PICTURE]
    assert sorted(s.image.content_type for s in pictures) == ["image/jpeg", "image/png"]
    assert {s.image.sha1 for s in pictures} == {hashlib.sha1(png.read_bytes()).hexdigest(), hashlib.sha1(jpeg.read_bytes()).hexdigest()}
    assert pictures[0].image.dpi == (144, 144), pictures[0].image.dpi
    assert len(p.slides) == 2
    return f"pptx: {len(p.slides)} slides, {len(pictures)} pictures on slide 1, table {len(table.rows)}x{len(table.columns)}"


def check_openpyxl(root):
    path = root / "formulas.xlsx"
    b = openpyxl.Workbook()
    s = b.active
    s.title = "Data"
    s.append(["Month", "Sales"])
    for month, sales in (("Jan", 10), ("Feb", 14), ("Mar", 9)):
        s.append([month, sales])
    s["B5"] = "=SUM(B2:B4)"
    chart = BarChart()
    chart.title = "Sales"
    chart.add_data(Reference(s, min_col=2, min_row=1, max_row=4), titles_from_data=True)
    chart.set_categories(Reference(s, min_col=1, min_row=2, max_row=4))
    s.add_chart(chart, "D2")
    b.save(path)

    b = openpyxl.load_workbook(path)
    s = b["Data"]
    assert s["B5"].value == "=SUM(B2:B4)"
    assert len(s._charts) == 1, "openpyxl lost its own chart on reload"
    s.append(["Apr", 11])
    s["B5"] = None
    s["B6"] = "=SUM(B2:B5)"
    s["C6"] = "=AVERAGE(B2:B5)"
    b.save(path)

    b = openpyxl.load_workbook(path)
    s = b["Data"]
    assert (s["B6"].value, s["C6"].value) == ("=SUM(B2:B5)", "=AVERAGE(B2:B5)")
    assert len(s._charts) == 1 and parts(path, "xl/charts/") == ["xl/charts/chart1.xml"]
    return f"openpyxl: formulas kept, {len(s._charts)} chart after reopen, {s.max_row} rows"


def check_xlsxwriter(root):
    path = root / "xlsxwriter.xlsx"
    b = xlsxwriter.Workbook(str(path))
    s = b.add_worksheet("Report")
    bold = b.add_format({"bold": True})
    red = b.add_format({"color": "red", "italic": True})
    s.write_rich_string("A1", "Total ", bold, "sales", " in ", red, "2026")
    s.write_column("A3", ["Q1", "Q2", "Q3", "Q4"])
    s.write_column("B3", [5, 7, 6, 9])
    s.write_formula("B7", "=SUM(B3:B6)", None, 27)
    chart = b.add_chart({"type": "line"})
    chart.add_series({"name": "Sales", "categories": "=Report!$A$3:$A$6", "values": "=Report!$B$3:$B$6"})
    s.insert_chart("D2", chart)
    b.close()
    assert parts(path, "xl/charts/") == ["xl/charts/chart1.xml"]

    # XlsxWriter only writes; the model edits its output with openpyxl.
    b = openpyxl.load_workbook(path, rich_text=True)
    s = b["Report"]
    rich = s["A1"].value
    assert isinstance(rich, CellRichText) and str(rich) == "Total sales in 2026", repr(rich)
    assert s["B7"].value == "=SUM(B3:B6)"
    charts = len(s._charts)
    s["C7"] = "=B7/4"
    s["A8"] = "edited"
    b.save(path)

    b = openpyxl.load_workbook(path, rich_text=True)
    s = b["Report"]
    assert str(s["A1"].value) == "Total sales in 2026" and isinstance(s["A1"].value, CellRichText)
    assert (s["C7"].value, s["A8"].value) == ("=B7/4", "edited")
    assert len(s._charts) == charts
    return f"XlsxWriter: rich text and formula kept through openpyxl, {charts} chart(s) read back, {len(parts(path, 'xl/charts/'))} chart part(s) after edit"


def run(root):
    png = picture(root, "figure.png", (320, 200), "navy", "PNG")
    jpeg = picture(root, "photo.jpg", (240, 160), "darkred", "JPEG")
    assert etree.fromstring(b"<ok/>").tag == "ok"
    assert DEFUSEDXML and LXML, (DEFUSEDXML, LXML)
    return [check_docx(root, png, jpeg), check_pptx(root, png, jpeg), check_openpyxl(root), check_xlsxwriter(root)]


if __name__ == "__main__":
    import platform
    with warnings.catch_warnings(record=True) as raised:
        warnings.simplefilter("always")
        with TemporaryDirectory() as tmp:
            results = run(Path(tmp))
    print(platform.machine(), sys.version.split()[0], "bytecode:", "off" if sys.dont_write_bytecode else "on")
    print(", ".join(f"{name} {importlib.metadata.version(name)}" for name in DISTRIBUTIONS))
    print("lxml", etree.__file__)
    print("Pillow", _imaging.__file__)
    for line in results:
        print(line)
    for warning in raised:
        print("warning:", warning.category.__name__, warning.filename, warning.lineno, warning.message)
    print("ok")
