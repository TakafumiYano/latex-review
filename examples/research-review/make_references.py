"""Build the two-page bibliography from the checked source catalogs."""
from pathlib import Path
import json
import re

root = Path(__file__).resolve().parent
sources = []
for name in ("root_sources.json", "research_sources.json"):
    sources.extend(json.loads((root / name).read_text())["sources"])
by_key = {}
for source in sources:
    key = source["key"]
    if key in by_key and by_key[key]["url"] != source["url"]:
        raise ValueError(f"Conflicting bibliography key: {key}")
    by_key[key] = source
used = []
for file in sorted((root / "sections").glob("*.tex")):
    for match in re.finditer(r"\\(?:cite|sources)\{([^}]+)\}", file.read_text()):
        for key in match.group(1).split(","):
            if key not in used:
                used.append(key)
assert not set(used) - set(by_key), f"Missing references: {set(used) - set(by_key)}"

def escape(value):
    replacements = {"&": r"\&", "%": r"\%", "_": r"\_", "#": r"\#", "$": r"\$",
                    "{": r"\{", "}": r"\}", "^": r"\textasciicircum{}",
                    "~": r"\textasciitilde{}", "\\": r"\textbackslash{}"}
    return "".join(replacements.get(character, character) for character in str(value))

lines = [r"\clearpage\phantomsection\label{page:29}\pdfbookmark[1]{29. 参考文献}{references-one}",
         r"\begin{fullwidth}", r"\begin{thebibliography}{99}",
         r"\fontsize{9.4}{13}\selectfont\setlength{\itemsep}{7pt}\setlength{\parskip}{0pt}"]
mid = (len(used) + 1) // 2
for index, key in enumerate(used):
    if index == mid:
        lines.extend([r"\newpage\phantomsection\label{page:30}\pdfbookmark[1]{30. 参考文献・続き}{references-two}",
                      r"\noindent{\sffamily\Large\color{ink}参考文献・続き}\par\vspace{8pt}"])
    source = by_key[key]
    authors = source["authors"]
    authors = ", ".join(authors[:3]) + (" et al." if len(authors) > 3 else "") if isinstance(authors, list) else authors
    pages = ", ".join(map(str, source.get("pages", [])))
    lines.append(r"\bibitem{" + key + "} " + escape(authors) + " (" + escape(source["year"]) + "). " +
                 r"\textit{" + escape(source["title"]) + "}. " + r"\href{" + source["url"].replace("%", r"\%") +
                 r"}{公開資料}" + (r"\quad 本文: p.\," + pages if pages else "") + "." +
                 r"\par{\fontsize{8.6}{11.5}\selectfont\color{muted}参照内容: " + escape(source["verified_points"][0]) + r"\par}")
lines.extend([r"\end{thebibliography}",
              r"\vspace{4pt}\noindent{\footnotesize 公開ページ確認日: 2026年12月12日。図版は全て自作であり、引用元の図を転載していません。書誌、URL、確認した要点と限界はソースカタログにも保存しています。}",
              r"\end{fullwidth}"])
(root / "references.tex").write_text("\n".join(lines) + "\n")
(root / "sources.json").write_text(json.dumps({"checked_on": "2026-12-12", "sources": [by_key[key] for key in used]}, ensure_ascii=False, indent=2))
print(f"{len(used)} references; split after {mid}")
