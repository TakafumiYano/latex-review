#!/usr/bin/env python3
"""Package a built native app and the recipient's Codex setup instructions."""
import argparse
import plistlib
import re
import shutil
import subprocess
import tempfile
import unicodedata
import zipfile
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("archive", type=Path)
    args = parser.parse_args()
    app, archive = args.app.resolve(), args.archive.resolve()
    if archive.exists():
        parser.error("Choose a new archive path; existing distributions are not overwritten.")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    support = info.get("LaTeXReviewSupportDirectory", "LaTeX Review")
    version = info["CFBundleShortVersionString"]
    docs = Path(__file__).resolve().parents[1] / "native/distribution"
    archive.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="latex-review-distribution-") as temporary:
        package = Path(temporary) / archive.stem
        package.mkdir()
        shutil.copytree(app, package / app.name, symlinks=True)
        for name in ["はじめに.txt", "Codexへの依頼文.txt", "CODEX_SETUP.md", "AGENTS.md.template"]:
            content = (docs / name).read_text()
            content = content.replace("LaTeX Review.app", app.name)
            content = re.sub(r"LaTeX-Review-\d+\.\d+\.\d+-AppleSilicon", lambda _: archive.stem, content)
            content = content.replace("Application Support/LaTeX Review", f"Application Support/{support}")
            content = re.sub(r"LaTeX レビュー \d+\.\d+\.\d+", lambda _: f"LaTeX レビュー {version}", content)
            if support != "LaTeX Review":
                content += "\nこのGit機能版は既存版と別名で配置し、設定・サンプルも別の保存先を使います。同じ原稿を両アプリで同時に編集しないでください。\n"
            (package / ("AGENTS.md" if name.endswith(".template") else name)).write_text(content)
        # Python writes the UTF-8 flag for Japanese filenames and retains Unix
        # mode bits. Some platform ZIP commands omit that encoding flag.
        with zipfile.ZipFile(archive, "x", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as target:
            for source in sorted(package.rglob("*")):
                if source.is_symlink():
                    raise RuntimeError(f"Unexpected symlink in distribution: {source}")
                relative = unicodedata.normalize("NFC", source.relative_to(package.parent).as_posix())
                target.write(source, relative)
        with zipfile.ZipFile(archive) as target:
            if target.testzip() is not None:
                raise RuntimeError("ZIP CRC validation failed")
        # Verify the artifact users actually receive, including executable modes.
        extracted = Path(temporary) / "extracted"
        subprocess.run(["ditto", "-x", "-k", str(archive), str(extracted)], check=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", str(extracted / archive.stem / app.name)], check=True)
    print(archive)


if __name__ == "__main__":
    main()
