#!/usr/bin/env python3
"""Offline reader for LaTeX Review diagnostics, using only the Python stdlib.

Never extracts ZIP members or executes their contents. Optional symbolication
uses only the developer's local symbol archive and Apple's system xcrun tools.
"""
import argparse
import datetime as dt
import json
from pathlib import Path
import re
import stat
import struct
import subprocess
import sys
import uuid
import zipfile

MAX_ARCHIVE = 32 * 1024 * 1024
MAX_TOTAL = 32 * 1024 * 1024
MAX_MEMBER = 8 * 1024 * 1024
MAX_MEMBERS = 128
MAX_EVENTS = 100000
UUID_RE = re.compile(r"^[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$")
EVENTS = set("session.started session.ended backend.started backend.ready backend.exited backend.start_failed request.started request.completed request.failed pdf.load_started pdf.loaded pdf.load_failed pdf.replaced pdf.selection pdf.selection_rejected ui.action diagnostics.exported job.started job.completed job.failed job.cancelled process.started process.exited process.failed build.started build.completed".split())
ID_FIELDS = set("action_id request_id job_id build_id document_generation process_id".split())
NUMBER_FIELDS = set("pid exit_code page page_count comment_count status_code duration_ms status code child_pid".split())
BOOL_FIELDS = set("timed_out expected current_document busy pdf_stale".split())
ENUM_FIELDS = set("operation reason kind result role engine".split())


class DiagnosticError(Exception):
    pass


def uuid_value(value):
    return str(uuid.UUID(value)).upper() if isinstance(value, str) and UUID_RE.fullmatch(value) else None


def integer(value, maximum=2**64 - 1, minimum=0):
    return value if type(value) is int and minimum <= value <= maximum else None


def scalar_text(value, pattern=r"[A-Za-z0-9_.-]{1,100}"):
    return value if isinstance(value, str) and re.fullmatch(pattern, value) else None


def timestamp(value):
    if not isinstance(value, str) or len(value) > 40:
        return None
    try:
        parsed = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
        return parsed.astimezone(dt.timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z") if parsed.tzinfo else None
    except (ValueError, OverflowError):
        return None


def parse_json(data):
    try:
        return json.loads(data, parse_constant=lambda _: (_ for _ in ()).throw(ValueError("Nonfinite JSON number")))
    except (ValueError, UnicodeError, RecursionError) as error:
        raise DiagnosticError("Invalid JSON diagnostic data") from error


def check_directory_end(file):
    """Bound central-directory allocation before ZipFile builds its member list."""
    size = file.stat().st_size
    if size > MAX_ARCHIVE:
        raise DiagnosticError("ZIP exceeds the 32 MiB archive limit")
    with file.open("rb") as handle:
        handle.seek(max(0, size - 65557))
        tail = handle.read(65557)
    offset = tail.rfind(b"PK\x05\x06")
    if offset < 0 or len(tail) - offset < 22:
        raise DiagnosticError("ZIP end record is missing")
    _, disk, start_disk, count_disk, count, directory_size, _, comment_size = struct.unpack_from("<4s4H2IH", tail, offset)
    if disk or start_disk or count_disk != count or count > MAX_MEMBERS or directory_size > MAX_MEMBERS * 2048:
        raise DiagnosticError("Split, ZIP64 or excessive-member archives are unsupported")
    if offset + 22 + comment_size != len(tail):
        raise DiagnosticError("ZIP trailing data is unsupported")


def read_archive(file):
    check_directory_end(file)
    try:
        with zipfile.ZipFile(file) as archive:
            infos = archive.infolist()
            if len(infos) > MAX_MEMBERS or sum(info.file_size for info in infos) > MAX_TOTAL:
                raise DiagnosticError("ZIP exceeds member or uncompressed-size limits")
            files, names = {}, set()
            for info in infos:
                name = info.filename
                parts = name.rstrip("/").split("/")
                if not name or len(name) > 256 or "\\" in name or any(part in ("", ".", "..") for part in parts) or any(ord(char) < 32 for char in name) or ":" in name:
                    raise DiagnosticError("Unsafe ZIP member path")
                if name in names:
                    raise DiagnosticError("Duplicate ZIP member")
                names.add(name)
                mode = info.external_attr >> 16
                if stat.S_ISLNK(mode) or (stat.S_IFMT(mode) not in (0, stat.S_IFREG, stat.S_IFDIR)):
                    raise DiagnosticError("ZIP links and special files are unsupported")
                if info.flag_bits & 1 or info.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
                    raise DiagnosticError("Encrypted or unsupported-compression ZIP member")
                relative = name[len("Diagnostics/"):] if name.startswith("Diagnostics/") else name
                if info.is_dir():
                    if relative not in ("", "Diagnostics/") and not re.fullmatch(r"[A-Fa-f0-9]{8}/", relative):
                        raise DiagnosticError("Unknown diagnostic directory")
                    continue
                if info.file_size > MAX_MEMBER:
                    raise DiagnosticError("Diagnostic member exceeds 8 MiB")
                if relative not in ("manifest.json", "README.txt") and not re.fullmatch(r"[A-Fa-f0-9]{8}/(?:native(?:\.previous)?\.jsonl|backend-[0-9]+(?:\.1)?\.jsonl|crash-sanitized\.ips\.json)", relative):
                    raise DiagnosticError("Unexpected diagnostic file")
                if relative in files:
                    raise DiagnosticError("Duplicate normalized diagnostic member")
                # README may contain the user's manually written description;
                # this analyzer intentionally does not read or reproduce it.
                if relative == "README.txt":
                    files[relative] = None
                    continue
                limit = 64 * 1024 if relative == "manifest.json" else MAX_MEMBER
                if info.file_size > limit:
                    raise DiagnosticError("Diagnostic file exceeds its size limit")
                with archive.open(info) as source:
                    data = source.read(limit + 1)
                if len(data) > limit or len(data) != info.file_size:
                    raise DiagnosticError("Diagnostic file size mismatch")
                files[relative] = data
            return files
    except (zipfile.BadZipFile, RuntimeError, NotImplementedError) as error:
        raise DiagnosticError("Invalid or unsupported ZIP") from error


def safe_session(raw):
    if not isinstance(raw, dict) or not uuid_value(raw.get("session_id")):
        raise DiagnosticError("Invalid session metadata")
    result = {"session_id": uuid_value(raw["session_id"])}
    for key in ("binary_uuid", "archive_id"):
        if uuid_value(raw.get(key)):
            result[key] = uuid_value(raw[key])
    for key in ("source_sha256", "source_commit"):
        pattern = r"[a-fA-F0-9]{64}" if key == "source_sha256" else r"[a-fA-F0-9]{40,64}"
        if scalar_text(raw.get(key), pattern):
            result[key] = raw[key].lower()
    for key in ("version", "build"):
        if scalar_text(raw.get(key), r"[0-9]+(?:\.[0-9]+){0,4}"):
            result[key] = raw[key]
    for key in ("bundle_id", "architecture"):
        if scalar_text(raw.get(key)):
            result[key] = raw[key]
    if type(raw.get("source_dirty")) is bool:
        result["source_dirty"] = raw["source_dirty"]
    if timestamp(raw.get("started_at")):
        result["started_at"] = timestamp(raw["started_at"])
    if integer(raw.get("pid"), 2**31 - 1, 2) is not None:
        result["pid"] = raw["pid"]
    result["termination"] = raw.get("termination") if raw.get("termination") in ("running", "unconfirmed", "crash_report_found", "clean") else "unknown"
    return result


def safe_event(raw, sessions):
    if not isinstance(raw, dict) or type(raw.get("schema_version")) is not int or raw["schema_version"] != 1:
        return None
    session = uuid_value(raw.get("session_id"))
    if session not in sessions or not isinstance(raw.get("event"), str) or raw["event"] not in EVENTS or raw.get("process") not in ("native", "backend") or not timestamp(raw.get("time")):
        return None
    result = {"time": timestamp(raw["time"]), "session_id": session, "process": raw["process"], "event": raw["event"], "fields": {}}
    for key in ("pid", "seq", "elapsed_ms"):
        if integer(raw.get(key), 2**63 - 1) is not None:
            result[key] = raw[key]
    fields = raw.get("fields")
    if isinstance(fields, dict):
        for key, value in fields.items():
            if key in ID_FIELDS and uuid_value(value):
                result["fields"][key] = uuid_value(value)
            elif key in NUMBER_FIELDS and integer(value, 2**31 - 1, -(2**31)) is not None:
                result["fields"][key] = value
            elif key in BOOL_FIELDS and type(value) is bool:
                result["fields"][key] = value
            elif key in ENUM_FIELDS and scalar_text(value, r"[a-z_]+(?:\.[a-z_]+)?"):
                result["fields"][key] = value
            elif key == "signal" and (integer(value, 128) is not None or scalar_text(value, r"SIG[A-Z0-9]{2,12}")):
                result["fields"][key] = value
    return result


def safe_frame(raw):
    if not isinstance(raw, dict):
        return {}
    result = {}
    for key in ("imageIndex", "imageOffset", "symbolLocation"):
        if integer(raw.get(key)) is not None:
            result[key] = raw[key]
    symbol = raw.get("symbol")
    if isinstance(symbol, str) and len(symbol) <= 500 and scalar_text(symbol, r"[A-Za-z0-9_$ .,:;~+*<>=!&|^?(){}\[\]#-]+") and ".." not in symbol:
        result["symbol"] = symbol
    return result


def safe_crash(raw):
    if not isinstance(raw, dict) or raw.get("format") != "sanitized_apple_ips_v1":
        raise DiagnosticError("Unknown crash diagnostic schema")
    result = {"format": raw["format"], "exception": {}, "termination": {}, "usedImages": [], "threads": []}
    for key in ("pid", "faultingThread", "uptime"):
        if integer(raw.get(key)) is not None:
            result[key] = raw[key]
    for key in ("captureTime", "procLaunch"):
        if timestamp(raw.get(key)):
            result[key] = timestamp(raw[key])
    exception = raw.get("exception", {})
    if isinstance(exception, dict):
        for key in ("type", "signal"):
            if scalar_text(exception.get(key), r"(?:EXC_[A-Z_]+|SIG[A-Z0-9]{2,12})"):
                result["exception"][key] = exception[key]
        codes = exception.get("rawCodes")
        if isinstance(codes, list):
            result["exception"]["rawCodes"] = [value for value in codes[:8] if integer(value) is not None]
    termination = raw.get("termination", {})
    if isinstance(termination, dict):
        for key in ("code", "flags"):
            if integer(termination.get(key)) is not None:
                result["termination"][key] = termination[key]
        if scalar_text(termination.get("namespace"), r"[A-Z_]{1,32}"):
            result["termination"]["namespace"] = termination["namespace"]
    images = raw.get("usedImages", [])
    if not isinstance(images, list) or len(images) > 2048:
        raise DiagnosticError("Invalid crash image list")
    for raw_image in images:
        image = {}
        if isinstance(raw_image, dict):
            for key in ("base", "size"):
                if integer(raw_image.get(key)) is not None:
                    image[key] = raw_image[key]
            if uuid_value(raw_image.get("uuid")):
                image["uuid"] = uuid_value(raw_image["uuid"])
            for key in ("arch", "name"):
                if scalar_text(raw_image.get(key)):
                    image[key] = raw_image[key]
        result["usedImages"].append(image)
    threads = raw.get("threads", [])
    if not isinstance(threads, list) or len(threads) > 256:
        raise DiagnosticError("Invalid crash thread list")
    for thread in threads:
        if not isinstance(thread, dict) or not isinstance(thread.get("frames", []), list) or len(thread.get("frames", [])) > 512:
            raise DiagnosticError("Invalid crash frame list")
        result["threads"].append({"triggered": thread.get("triggered") is True, "frames": [safe_frame(frame) for frame in thread.get("frames", [])]})
    if "lastExceptionBacktrace" in raw:
        frames = raw["lastExceptionBacktrace"]
        if not isinstance(frames, list) or len(frames) > 512:
            raise DiagnosticError("Invalid exception backtrace")
        result["lastExceptionBacktrace"] = [safe_frame(frame) for frame in frames]
    return result


def run_tool(arguments):
    try:
        result = subprocess.run(arguments, capture_output=True, text=True, timeout=20, check=False)
        if result.returncode:
            return None
        return result.stdout[:1024 * 1024]
    except (OSError, subprocess.TimeoutExpired):
        return None


def matching_symbols(session, root, runner=run_tool):
    result = {"status": "not_requested"}
    if root is None:
        return result
    result["status"] = "unmatched"
    binary = session.get("binary_uuid")
    archive_id = session.get("archive_id")
    digest = session.get("source_sha256")
    if not binary or not archive_id or not digest:
        result["reason"] = "Session lacks exact binary UUID, archive ID or source hash; no fallback match attempted."
        return result
    root = Path(root).resolve()
    candidates = [root / binary_case / archive_case for binary_case in (binary, binary.lower()) for archive_case in (archive_id, archive_id.lower())] + [root]
    selected = None
    for candidate in candidates:
        metadata = candidate / "build-info.json"
        if not metadata.is_file() or metadata.is_symlink() or metadata.stat().st_size > 64 * 1024:
            continue
        try:
            info = parse_json(metadata.read_bytes())
        except DiagnosticError:
            continue
        if not isinstance(info, dict) or info.get("schema_version") != 1:
            continue
        if uuid_value(info.get("binary_uuid")) == binary and uuid_value(info.get("archive_id")) == archive_id and isinstance(info.get("source_sha256"), str) and info["source_sha256"].lower() == digest:
            selected = candidate.resolve()
            break
    if selected is None:
        result["reason"] = "No exact build-info match; UUID, archive ID and source hash must all match."
        return result
    dwarf = selected / "LaTeXReview.dSYM/Contents/Resources/DWARF/LaTeXReview"
    if not dwarf.is_file() or dwarf.is_symlink():
        result["reason"] = "Matching metadata exists but its dSYM is missing."
        return result
    output = runner(["/usr/bin/xcrun", "dwarfdump", "--uuid", str(dwarf)])
    matches = re.findall(r"UUID:\s+([0-9A-Fa-f-]{36})\s+\(([^)]+)\)", output or "")
    architecture = session.get("architecture")
    if not any(uuid_value(value) == binary and arch == architecture for value, arch in matches):
        result["reason"] = "dSYM UUID/architecture verification failed or xcrun is unavailable."
        return result
    return {"status": "matched", "archive_id": archive_id, "binary_uuid": binary, "source_sha256": digest,
            "architecture": architecture, "dwarf": str(dwarf)}


def symbolicate(crash, session, symbols, runner=run_tool):
    # Preserve every original technical frame; resolved names are an additional
    # field. Never substitute a mismatched build, infer a load address, or run an
    # executable from the ZIP or symbol archive.
    if symbols.get("status") != "matched":
        return 0
    groups = {}
    frames = [frame for thread in crash["threads"] for frame in thread["frames"]] + crash.get("lastExceptionBacktrace", [])
    for frame in frames:
        index, offset = frame.get("imageIndex"), frame.get("imageOffset")
        if integer(index, len(crash["usedImages"]) - 1) is None or integer(offset) is None:
            continue
        image = crash["usedImages"][index]
        base, size = image.get("base"), image.get("size")
        if image.get("uuid") != session.get("binary_uuid") or image.get("arch") != symbols["architecture"] or integer(base) is None or integer(size, minimum=1) is None or offset >= size or base + offset >= 2**64:
            continue
        groups.setdefault(base, []).append((base + offset, frame))
    resolved = 0
    for base, group in groups.items():
        unique = sorted(set(address for address, _ in group))
        names = {}
        for start in range(0, len(unique), 128):
            addresses = unique[start:start + 128]
            output = runner(["/usr/bin/xcrun", "atos", "-arch", symbols["architecture"], "-o", symbols["dwarf"], "-l", hex(base)] + [hex(address) for address in addresses])
            lines = (output or "").splitlines()
            if len(lines) != len(addresses):
                continue
            for address, line in zip(addresses, lines):
                if line and len(line) <= 2000 and not re.fullmatch(r"0x[0-9a-fA-F]+", line.strip()):
                    # Developer symbol paths can appear here; output is local
                    # and is never merged back into the user's shareable ZIP.
                    names[address] = line
        for address, frame in group:
            if address in names:
                frame["resolved_symbol"] = names[address]
                resolved += 1
    return resolved


def analyze(file, symbols_root=None, runner=run_tool):
    files = read_archive(Path(file))
    if "manifest.json" not in files:
        raise DiagnosticError("manifest.json is missing")
    manifest = parse_json(files["manifest.json"])
    if not isinstance(manifest, dict) or type(manifest.get("schema_version")) is not int or manifest["schema_version"] != 1 or manifest.get("collector") != "local_allowlist_v1":
        raise DiagnosticError("Unknown manifest schema or collector")
    sessions = manifest.get("sessions")
    if not isinstance(sessions, list) or not 1 <= len(sessions) <= 10:
        raise DiagnosticError("Invalid session list")
    sessions = [safe_session(session) for session in sessions]
    session_map = {session["session_id"]: session for session in sessions}
    prefixes = {session["session_id"][:8]: session for session in sessions}
    if len(session_map) != len(sessions) or len(prefixes) != len(sessions):
        raise DiagnosticError("Ambiguous session identifiers")
    report = {"schema_version": 1, "generated_at": timestamp(manifest.get("generated_at")), "sessions": sessions, "timeline": [], "crashes": [], "warnings": []}
    for key in ("os_version", "architecture"):
        if scalar_text(manifest.get(key)):
            report[key] = manifest[key]
    skipped = 0
    for name, data in files.items():
        if "/" not in name:
            continue
        session = prefixes.get(name.split("/")[0].upper())
        if session is None:
            raise DiagnosticError("File does not belong to a manifest session")
        if name.endswith(".jsonl"):
            for line in data.splitlines():
                if not line.strip():
                    continue
                if len(line) > 16 * 1024:
                    skipped += 1
                    continue
                try:
                    event = safe_event(parse_json(line), session_map)
                except DiagnosticError:
                    event = None
                if event is None or event["session_id"] != session["session_id"]:
                    skipped += 1
                    continue
                report["timeline"].append(event)
                if len(report["timeline"]) > MAX_EVENTS:
                    raise DiagnosticError("Too many diagnostic events")
        elif name.endswith(".ips.json"):
            crash = safe_crash(parse_json(data))
            symbols = matching_symbols(session, symbols_root, runner)
            count = symbolicate(crash, session, symbols, runner)
            report["crashes"].append({"session_id": session["session_id"], "symbols": symbols, "resolved_frames": count, "report": crash})
    report["timeline"].sort(key=lambda event: (event["time"], event.get("pid", 0), event.get("seq", 0)))
    if skipped:
        report["warnings"].append(f"Skipped {skipped} incomplete, unknown-schema or invalid log records.")
    report["warnings"].append("The final operation is evidence for investigation, not proof of the crash cause. Unconfirmed termination may mean force quit or power loss.")
    return report


def render(report):
    lines = ["LaTeX Review: offline diagnostic analysis", f"Generated: {report.get('generated_at') or 'unknown'}", f"OS: {report.get('os_version', 'unknown')} / {report.get('architecture', 'unknown')}", ""]
    for session in report["sessions"]:
        lines += [f"Session {session['session_id']}: {session['termination']}",
                  f"  App {session.get('version', '?')} build {session.get('build', '?')}; PID {session.get('pid', '?')}",
                  f"  UUID {session.get('binary_uuid', 'unknown')}; archive {session.get('archive_id', 'unknown')}",
                  f"  Source {session.get('source_commit', 'unknown')}; dirty={session.get('source_dirty', 'unknown')}; SHA256 {session.get('source_sha256', 'unknown')}"]
    lines += ["", "Timeline (UTC; action_id/request_id/job_id correlate processes):"]
    for event in report["timeline"]:
        fields = json.dumps(event["fields"], ensure_ascii=False, sort_keys=True)
        lines.append(f"{event['time']} [{event['session_id'][:8]}] {event['process']}:{event.get('pid', '?')} #{event.get('seq', '?')} +{event.get('elapsed_ms', '?')}ms {event['event']} {fields}")
    for item in report["crashes"]:
        crash, symbols = item["report"], item["symbols"]
        lines += ["", f"Crash {item['session_id']}: {json.dumps(crash['exception'], sort_keys=True)}", f"Symbols: {symbols['status']}; resolved frames: {item['resolved_frames']}"]
        if symbols.get("reason"):
            lines.append(symbols["reason"])
        lines.append("Images: " + json.dumps(crash["usedImages"], ensure_ascii=False, sort_keys=True))
        frame_groups = [(f"Thread {index}" + (" (triggered)" if thread.get("triggered") or crash.get("faultingThread") == index else ""), thread["frames"]) for index, thread in enumerate(crash["threads"])]
        if crash.get("lastExceptionBacktrace"):
            frame_groups.append(("Last exception backtrace", crash["lastExceptionBacktrace"]))
        for label, frames in frame_groups:
            lines.append(label)
            for index, frame in enumerate(frames):
                lines.append(f"  {index}: " + json.dumps(frame, ensure_ascii=False, sort_keys=True))
    lines += ["", "Notes:"] + ["- " + warning for warning in report["warnings"]]
    return "\n".join(lines) + "\n"


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("zip", type=Path)
    parser.add_argument("--symbols", type=Path, help="Developer's output/symbols root or exact archived build directory")
    parser.add_argument("--json", action="store_true", help="Emit machine-readable JSON instead of a text report")
    parser.add_argument("--output", type=Path, help="Write the local analysis to this file instead of stdout")
    args = parser.parse_args(argv)
    try:
        report = analyze(args.zip, args.symbols)
        output = json.dumps(report, ensure_ascii=False, indent=2) + "\n" if args.json else render(report)
        if args.output:
            args.output.write_text(output, encoding="utf-8")
        else:
            sys.stdout.write(output)
        return 0
    except (DiagnosticError, OSError) as error:
        # Do not echo arbitrary ZIP file content or exception payloads.
        message = str(error) if isinstance(error, DiagnosticError) else "Unable to read input or write output."
        sys.stderr.write("Diagnostic analysis failed: " + message + "\n")
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
