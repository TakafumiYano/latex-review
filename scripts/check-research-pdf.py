"""Inspect the research fixture PDF and produce page images + a QA manifest.

Requires PyMuPDF and Pillow. This is a fixture check, not a general PDF validator.
"""
import argparse
import hashlib
import json
from pathlib import Path

import pymupdf
from PIL import Image, ImageDraw

parser = argparse.ArgumentParser()
parser.add_argument("pdf", type=Path)
parser.add_argument("output", type=Path)
parser.add_argument("--expected-pages", type=int, default=30)
args = parser.parse_args()
args.output.mkdir(parents=True, exist_ok=True)
doc = pymupdf.open(args.pdf)
issues = []
if len(doc) != args.expected_pages:
    issues.append(f"Expected {args.expected_pages} pages, found {len(doc)}")
pages = []
for index, page in enumerate(doc):
    number = index + 1
    text = page.get_text()
    images = page.get_image_info()
    if len(text.strip()) < 100:
        issues.append(f"Page {number}: unexpectedly little text")
    if 3 <= number <= 28 and not images:
        issues.append(f"Page {number}: expected an external image")
    if "[?]" in text or "�" in text:
        issues.append(f"Page {number}: unresolved citation or replacement glyph")
    for block in page.get_text("dict")["blocks"]:
        if block["type"] != 0:
            continue
        x0, y0, x1, y1 = block["bbox"]
        if x0 < -1 or y0 < -1 or x1 > page.rect.width + 1 or y1 > page.rect.height + 1:
            issues.append(f"Page {number}: text extends beyond the page")
    pixmap = page.get_pixmap(matrix=pymupdf.Matrix(1.5, 1.5), alpha=False)
    pixmap.save(args.output / f"page-{number:02d}.png")
    pages.append({"page": number, "textCharacters": len(text), "imagePlacements": len(images),
                  "links": len(page.get_links()), "imageRectsTopLeft": [image["bbox"] for image in images]})

for start in range(0, len(doc), 6):
    sheet = Image.new("RGB", (1000, 2180), "#e8edf1")
    draw = ImageDraw.Draw(sheet)
    for offset, number in enumerate(range(start + 1, min(start + 7, len(doc) + 1))):
        with Image.open(args.output / f"page-{number:02d}.png") as image:
            image.thumbnail((480, 680))
            x, y = (offset % 2) * 500 + 10, (offset // 2) * 725 + 30
            sheet.paste(image, (x, y))
            draw.text((x, y - 20), f"Page {number:02d}", fill="#203b4b")
    sheet.save(args.output / f"contact-{start // 6 + 1}.jpg", quality=92)

result = {"pdf": str(args.pdf.resolve()), "sha256": hashlib.sha256(args.pdf.read_bytes()).hexdigest(),
          "pageCount": len(doc), "imagePlacements": sum(p["imagePlacements"] for p in pages),
          "uniqueEmbeddedImages": len({im[0] for page in doc for im in page.get_images()}),
          "textCharacters": sum(p["textCharacters"] for p in pages),
          "issues": issues, "pages": pages}
(args.output / "pdf-qa.json").write_text(json.dumps(result, ensure_ascii=False, indent=2))
print(json.dumps({key: result[key] for key in ["pageCount", "imagePlacements", "uniqueEmbeddedImages", "textCharacters", "issues"]}, ensure_ascii=False))
raise SystemExit(bool(issues))
