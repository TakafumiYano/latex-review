"""Verify a ZIP from ProjectExportSmoke and rebuild its extracted LaTeX.

This integration check requires Tectonic and PyMuPDF. It uses only an isolated
test output directory and never compiles into the original project.
"""
import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import subprocess
from zipfile import ZipFile

import pymupdf

parser = argparse.ArgumentParser()
parser.add_argument("archive", type=Path)
parser.add_argument("fixture", type=Path)
parser.add_argument("output", type=Path)
parser.add_argument("--tectonic", required=True, type=Path)
args = parser.parse_args()
args.output.mkdir(parents=True, exist_ok=True)
unpacked = args.output / "unpacked"
assert not unpacked.exists(), "Use an unused output directory"
unpacked.mkdir()

with ZipFile(args.archive) as archive:
    assert archive.testzip() is None, "ZIP CRC failure"
    names = archive.namelist()
    assert len(names) == len(set(names)), "Duplicate ZIP entry"
    for info in archive.infolist():
        relative = PurePosixPath(info.filename)
        assert not relative.is_absolute() and ".." not in relative.parts
        assert not any(part.startswith(".") for part in relative.parts), info.filename
        if any(ord(char) > 127 for char in info.filename):
            assert info.flag_bits & 0x800, "Non-ASCII filename lacks UTF-8 flag"
        if info.is_dir():
            continue
        data = archive.read(info)
        assert not any(marker in data for marker in [
            b"INTERNAL_COMMENT_DO_NOT_EXPORT", b"INTERNAL_CROP_DO_NOT_EXPORT",
            b"TEST_ONLY_SECRET", b"TEST_LOG_DO_NOT_EXPORT",
            b"PRIVATE_OPTIONAL_NOTE_DO_NOT_EXPORT",
        ]), f"Internal test marker leaked: {info.filename}"
        if relative.parts[0] == "source":
            original = args.fixture.joinpath(*relative.parts[1:])
            assert data == original.read_bytes(), f"Source changed: {info.filename}"
    assert "source/共有メモ.txt" in names
    assert "source/作業メモ.txt" not in names
    tex_files = [name for name in names if name.startswith("source/") and name.endswith(".tex")]
    png_files = [name for name in names if name.startswith("source/") and name.endswith(".png")]
    assert len(tex_files) == 30, len(tex_files)
    assert len(png_files) == 26, len(png_files)
    assert "README.txt" in names
    readme = archive.read("README.txt").decode("utf-8")
    assert "main.tex" in readme and "tectonic" in readme.lower()
    assert str(args.fixture.resolve()) not in readme
    pdfs = [name for name in names if name.startswith("preview/") and name.endswith(".pdf")]
    assert len(pdfs) == 1
    archive.extractall(unpacked)

metadata = json.loads((args.fixture / ".latex-review/project.json").read_text())
original_pdf = args.fixture / metadata["build"]["pdfFile"]
preview = unpacked / pdfs[0]
assert preview.read_bytes() == original_pdf.read_bytes(), "Preview differs from the successful build"
rebuilt = args.output / "rebuilt"
rebuilt.mkdir()
process = subprocess.run([
    str(args.tectonic.resolve()), "--synctex", "--keep-logs", "--outdir",
    str(rebuilt.resolve()), "main.tex",
], cwd=unpacked / "source", text=True, capture_output=True, timeout=180)
(args.output / "rebuild-output.txt").write_text(process.stdout + "\n" + process.stderr)
assert process.returncode == 0, process.stderr[-3000:]
before, after = pymupdf.open(preview), pymupdf.open(rebuilt / "main.pdf")
assert len(before) == len(after) == 30
assert [page.get_text() for page in before] == [page.get_text() for page in after], "Rebuilt page text differs"
before_images = len({image[0] for page in before for image in page.get_images()})
after_images = len({image[0] for page in after for image in page.get_images()})
assert before_images == after_images == 26
result = {
    "status": "passed", "archive": str(args.archive.resolve()),
    "archiveSHA256": hashlib.sha256(args.archive.read_bytes()).hexdigest(),
    "sourceTexFiles": len(tex_files), "sourcePNGFiles": len(png_files),
    "japaneseFilenamePreserved": True, "sourceBytesUnchanged": True,
    "internalDataExcluded": True, "previewMatchesBuild": True,
    "recompiledPages": len(after), "recompiledPageTextMatches": True,
    "recompiledEmbeddedImages": after_images,
}
(args.output / "portability-report.json").write_text(json.dumps(result, ensure_ascii=False, indent=2))
print(json.dumps(result, ensure_ascii=False))
