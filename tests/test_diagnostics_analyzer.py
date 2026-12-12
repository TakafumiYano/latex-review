import importlib.util
import json
from pathlib import Path
import stat
import tempfile
import unittest
import uuid
import zipfile

SPEC = importlib.util.spec_from_file_location("diagnostic_analyzer", Path(__file__).parents[1] / "scripts/analyze-diagnostics.py")
analyzer = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(analyzer)


class AnalyzerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.session_id, self.binary, self.archive_id = [str(uuid.uuid4()).upper() for _ in range(3)]
        self.session = {"session_id": self.session_id, "binary_uuid": self.binary, "archive_id": self.archive_id,
                        "source_sha256": "1" * 64, "source_commit": "2" * 40, "source_dirty": True,
                        "architecture": "arm64", "version": "0.3.2", "build": "6", "pid": 1234, "termination": "crash_report_found"}
        self.manifest = {"schema_version": 1, "collector": "local_allowlist_v1", "generated_at": "2026-12-12T06:00:00.000Z", "sessions": [self.session]}
        self.crash = {"format": "sanitized_apple_ips_v1", "pid": 1234, "faultingThread": 0,
                      "exception": {"type": "EXC_BREAKPOINT", "signal": "SIGTRAP"},
                      "usedImages": [{"uuid": self.binary, "base": 0x100000000, "size": 4096, "arch": "arm64", "name": "LaTeXReview"}],
                      "threads": [{"triggered": True, "frames": [{"imageIndex": 0, "imageOffset": 32, "symbol": "oldSymbol", "symbolLocation": 8},
                                                                 {"imageIndex": 0, "imageOffset": 999999}]}]}

    def event(self, seq, process="native", **overrides):
        return {"schema_version": 1, "session_id": self.session_id, "time": f"2026-12-12T05:00:0{seq}.000Z", "elapsed_ms": seq * 1000,
                "pid": 1234 if process == "native" else 5678, "seq": seq, "process": process, "event": "request.started",
                "fields": {"operation": "build", "action_id": str(uuid.UUID(int=12))}, **overrides}

    def write_zip(self, extra=None, manifest=None):
        file = self.root / "diagnostics.zip"
        with zipfile.ZipFile(file, "w", zipfile.ZIP_DEFLATED) as archive:
            archive.writestr("Diagnostics/", "")
            archive.writestr("Diagnostics/manifest.json", json.dumps(manifest or self.manifest))
            for name, data in (extra or {}).items():
                archive.writestr(name, data)
        return file

    def test_merges_timeline_and_skips_invalid_records_without_extraction(self):
        directory = f"Diagnostics/{self.session_id[:8]}"
        file = self.write_zip({f"{directory}/native.jsonl": json.dumps(self.event(3)) + "\n" + '{"unfinished":',
                               f"{directory}/backend-5678.jsonl": "\n".join([json.dumps(self.event(1, "backend")), json.dumps(self.event(2, schema_version=99)), json.dumps(self.event(2, event={}))]),
                               "Diagnostics/README.txt": "PRIVATE-USER-DESCRIPTION"})
        report = analyzer.analyze(file)
        self.assertEqual([event["seq"] for event in report["timeline"]], [1, 3])
        self.assertIn("Skipped 3", report["warnings"][0])
        self.assertNotIn("PRIVATE-USER-DESCRIPTION", analyzer.render(report))
        self.assertFalse((self.root / "Diagnostics").exists())
        self.assertEqual(report["sessions"][0]["binary_uuid"], self.binary)

    def test_rejects_traversal_symlink_and_oversize_members(self):
        with self.assertRaisesRegex(analyzer.DiagnosticError, "Unsafe"):
            analyzer.analyze(self.write_zip({"../outside": "no"}))
        file = self.write_zip()
        with zipfile.ZipFile(file, "a") as archive:
            info = zipfile.ZipInfo(f"Diagnostics/{self.session_id[:8]}/native.jsonl")
            info.create_system = 3
            info.external_attr = (stat.S_IFLNK | 0o777) << 16
            archive.writestr(info, "/outside")
        with self.assertRaisesRegex(analyzer.DiagnosticError, "links"):
            analyzer.analyze(file)
        with self.assertRaisesRegex(analyzer.DiagnosticError, "8 MiB"):
            analyzer.analyze(self.write_zip({f"Diagnostics/{self.session_id[:8]}/native.jsonl": "x" * (analyzer.MAX_MEMBER + 1)}))

    def test_rejects_unknown_manifest_and_crash_schema(self):
        manifest = {**self.manifest, "schema_version": 2}
        with self.assertRaisesRegex(analyzer.DiagnosticError, "Unknown manifest"):
            analyzer.analyze(self.write_zip(manifest=manifest))
        with self.assertRaisesRegex(analyzer.DiagnosticError, "Unknown crash"):
            analyzer.analyze(self.write_zip({f"Diagnostics/{self.session_id[:8]}/crash-sanitized.ips.json": '{"format":"future"}'}))

    def symbol_archive(self, digest=None):
        symbols = self.root / "symbols"
        folder = symbols / self.binary / self.archive_id.lower()
        folder.mkdir(parents=True)
        (folder / "build-info.json").write_text(json.dumps({"schema_version": 1, **self.session, "source_sha256": digest or self.session["source_sha256"]}))
        dwarf = folder / "LaTeXReview.dSYM/Contents/Resources/DWARF/LaTeXReview"
        dwarf.parent.mkdir(parents=True)
        dwarf.write_bytes(b"test fixture")
        return symbols

    def test_unmatched_source_or_dsym_never_calls_atos(self):
        calls = []
        def runner(args):
            calls.append(args)
            return f"UUID: {uuid.uuid4()} (arm64) fixture\n"
        symbols = self.symbol_archive(digest="3" * 64)
        file = self.write_zip({f"Diagnostics/{self.session_id[:8]}/crash-sanitized.ips.json": json.dumps(self.crash)})
        report = analyzer.analyze(file, symbols, runner)
        self.assertEqual(report["crashes"][0]["symbols"]["status"], "unmatched")
        self.assertEqual(calls, [], "No tool is run for mismatching source metadata")
        info = symbols / self.binary / self.archive_id.lower() / "build-info.json"
        value = json.loads(info.read_text()); value["source_sha256"] = self.session["source_sha256"]; info.write_text(json.dumps(value))
        report = analyzer.analyze(file, symbols, runner)
        self.assertEqual(report["crashes"][0]["symbols"]["status"], "unmatched")
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][1:3], ["dwarfdump", "--uuid"])

    def test_exact_symbol_match_uses_aslr_base_and_preserves_original_frames(self):
        symbols = self.symbol_archive()
        calls = []
        def runner(args):
            calls.append(args)
            if args[1] == "dwarfdump":
                return f"UUID: {self.binary} (arm64) fixture\n"
            return "ReviewModel.loadPDF (in LaTeXReview) (ReviewModel.swift:500)\n"
        file = self.write_zip({f"Diagnostics/{self.session_id[:8]}/crash-sanitized.ips.json": json.dumps(self.crash)})
        report = analyzer.analyze(file, symbols, runner)
        item = report["crashes"][0]
        self.assertEqual(item["symbols"]["status"], "matched")
        self.assertEqual(item["resolved_frames"], 1)
        self.assertEqual(calls[1][-3:], ["-l", "0x100000000", "0x100000020"])
        frame = item["report"]["threads"][0]["frames"][0]
        self.assertEqual(frame["symbol"], "oldSymbol")
        self.assertEqual(frame["imageOffset"], 32)
        self.assertIn("ReviewModel.swift:500", frame["resolved_symbol"])
        self.assertNotIn("resolved_symbol", item["report"]["threads"][0]["frames"][1], "Out-of-image offsets are not symbolicated")


if __name__ == "__main__":
    unittest.main()
