#!/usr/bin/env python3
"""Validate a release-mac-published dispatch payload and verify the live channel database.

omacom/omarchy-pkgs' release-rc and promote workflows send repository_dispatch
`release-mac-published` after publishing a matching omarchy + omarchy-settings
pair into rc/aarch64 or stable/aarch64. This validates the untrusted payload
directly from $GITHUB_EVENT_PATH and checks the live pkgs.omarchy.org database
against image-builder/builder/channel_set.py's trust policy before starting
mac-release-pipeline.yml.

  release_dispatch.py validate-payload (--event-file EVENT_JSON | PAYLOAD_JSON)
  release_dispatch.py decide --payload PAYLOAD_JSON --db OMARCHY_DB
"""
from __future__ import annotations

import argparse
import bz2
import gzip
import hashlib
import importlib.util
import io
import json
import lzma
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile

ROOT = Path(__file__).resolve().parents[1]
HEX64 = re.compile(r"[0-9a-f]{64}")
CHANNELS = ("rc", "stable")
ZSTD_MAGIC = b"\x28\xb5\x2f\xfd"
GZIP_MAGIC = b"\x1f\x8b"
BZ2_MAGIC = b"BZh"
XZ_MAGIC = b"\xfd7zXZ\x00"
MAX_COMPRESSED_DB_BYTES = 32 * 1024 * 1024
MAX_DECOMPRESSED_DB_BYTES = 128 * 1024 * 1024
MAX_DESC_BYTES = 1024 * 1024


class Refusal(ValueError):
    """A payload or channel state that refuses to start the pipeline."""


def _load_channel_set():
    path = ROOT / "image-builder" / "builder" / "channel_set.py"
    spec = importlib.util.spec_from_file_location("channel_set", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


channel_set = _load_channel_set()


def escape_annotation(message: str) -> str:
    """Escape a GitHub Actions workflow-command annotation value."""
    return message.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


def read_strict_json(path: Path) -> object:
    if not path.is_file() or path.is_symlink():
        raise Refusal("JSON input is missing or unsafe")

    def reject_duplicates(pairs: list[tuple[str, object]]) -> dict[str, object]:
        result: dict[str, object] = {}
        for key, value in pairs:
            if key in result:
                raise Refusal(f"payload repeats key {key!r}")
            result[key] = value
        return result

    try:
        return json.loads(path.read_text(), object_pairs_hook=reject_duplicates)
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        raise Refusal(f"payload is not valid JSON: {error}") from error


def read_event_payload(event_path: Path) -> object:
    event = read_strict_json(event_path)
    if not isinstance(event, dict) or "client_payload" not in event:
        raise Refusal("event file has no client_payload")
    return event["client_payload"]


def validate_payload(document: object) -> dict[str, object]:
    """Validate and normalize a release-mac-published client_payload."""
    if not isinstance(document, dict):
        raise Refusal("payload must be a JSON object")
    schema = document.get("schema")
    if type(schema) is not int or schema != 1:
        raise Refusal(f"unsupported payload schema: {schema!r}")
    channel = document.get("channel")
    if not isinstance(channel, str) or channel not in CHANNELS:
        raise Refusal("channel must be rc or stable")
    arch = document.get("arch")
    if arch != "aarch64":
        raise Refusal("arch must be aarch64")
    release_tag = document.get("release_tag")
    if not isinstance(release_tag, str) or not release_tag:
        raise Refusal("release_tag is required")
    final_tag_on_rc = document.get("final_tag_on_rc")
    if type(final_tag_on_rc) is not bool:
        raise Refusal("final_tag_on_rc must be a boolean")

    try:
        expected_pkgver = channel_set.release_version(channel, release_tag)
    except ValueError:
        raise Refusal(f"release_tag is not a valid {channel} release tag") from None

    is_rc_tag = "-rc" in release_tag
    if channel == "stable":
        if final_tag_on_rc:
            raise Refusal("final_tag_on_rc must be false for stable")
    else:
        if is_rc_tag and final_tag_on_rc:
            raise Refusal(f"final_tag_on_rc must be false for rc tag {release_tag}")
        if not is_rc_tag and not final_tag_on_rc:
            raise Refusal(f"final_tag_on_rc must be true for final tag {release_tag} on rc")

    db_sha = document.get("database_sha256")
    if not isinstance(db_sha, str) or not HEX64.fullmatch(db_sha):
        raise Refusal("database_sha256 must be 64 lowercase hex characters")

    versions: dict[str, str] = {}
    for key in ("omarchy_version", "omarchy_settings_version"):
        value = document.get(key)
        if not isinstance(value, str) or not channel_set.VERSION.fullmatch(value):
            raise Refusal(f"{key} must be a valid package version")
        versions[key] = value
    if versions["omarchy_version"] != versions["omarchy_settings_version"]:
        raise Refusal("payload omarchy_version and omarchy_settings_version differ")
    if pkgver_of(versions["omarchy_version"]) != expected_pkgver:
        raise Refusal("payload package version does not match release_tag")

    return {
        "channel": channel,
        "arch": arch,
        "release_tag": release_tag,
        "final_tag_on_rc": final_tag_on_rc,
        "expected_pkgver": expected_pkgver,
        "database_sha256": db_sha,
        "omarchy_version": versions["omarchy_version"],
        "omarchy_settings_version": versions["omarchy_settings_version"],
    }


def pkgver_of(version: str) -> str:
    """Strip optional epoch and pkgrel from a pacman VERSION (1:4.6.0-1 -> 4.6.0)."""
    return re.sub(r"^[0-9]+:", "", version).rsplit("-", 1)[0]


def _read_bounded(stream: io.BufferedIOBase | io.RawIOBase, limit: int, label: str) -> bytes:
    chunks: list[bytes] = []
    total = 0
    while True:
        chunk = stream.read(min(65536, limit + 1 - total))
        if not chunk:
            return b"".join(chunks)
        total += len(chunk)
        if total > limit:
            raise Refusal(f"{label} exceeds {limit} bytes")
        chunks.append(chunk)


def _decompress_tar_bytes(raw: bytes, db_path: Path) -> bytes:
    if raw.startswith(ZSTD_MAGIC):
        try:
            from compression import zstd  # Python 3.14+
            with zstd.ZstdFile(io.BytesIO(raw)) as stream:
                return _read_bounded(stream, MAX_DECOMPRESSED_DB_BYTES, "decompressed channel database")
        except ImportError:
            zstd_bin = shutil.which("zstd")
            if zstd_bin is None:
                raise Refusal("zstd is required to inspect a Zstandard channel database") from None
            proc = subprocess.Popen([zstd_bin, "-dc", "--", str(db_path)],
                                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            assert proc.stdout is not None and proc.stderr is not None
            try:
                out = _read_bounded(proc.stdout, MAX_DECOMPRESSED_DB_BYTES, "decompressed channel database")
                err = proc.stderr.read(4096)
                proc.wait(timeout=30)
            except Exception:
                proc.kill()
                proc.wait()
                raise
            if proc.returncode != 0:
                raise Refusal(f"the channel database is not a valid Zstandard archive: {err.decode(errors='replace').strip()}")
            return out
        except OSError as error:
            raise Refusal(f"the channel database is not a valid Zstandard archive: {error}") from error
    if raw.startswith(GZIP_MAGIC):
        try:
            with gzip.GzipFile(fileobj=io.BytesIO(raw)) as stream:
                return _read_bounded(stream, MAX_DECOMPRESSED_DB_BYTES, "decompressed channel database")
        except (OSError, EOFError) as error:
            raise Refusal(f"the channel database is not a valid gzip archive: {error}") from error
    if raw.startswith(BZ2_MAGIC):
        try:
            with bz2.BZ2File(io.BytesIO(raw)) as stream:
                return _read_bounded(stream, MAX_DECOMPRESSED_DB_BYTES, "decompressed channel database")
        except (OSError, EOFError) as error:
            raise Refusal(f"the channel database is not a valid bzip2 archive: {error}") from error
    if raw.startswith(XZ_MAGIC):
        try:
            with lzma.LZMAFile(io.BytesIO(raw)) as stream:
                return _read_bounded(stream, MAX_DECOMPRESSED_DB_BYTES, "decompressed channel database")
        except (OSError, EOFError, lzma.LZMAError) as error:
            raise Refusal(f"the channel database is not a valid xz archive: {error}") from error
    if len(raw) > MAX_DECOMPRESSED_DB_BYTES:
        raise Refusal(f"channel database exceeds {MAX_DECOMPRESSED_DB_BYTES} bytes")
    return raw


def read_database_safe(db_path: Path) -> tuple[str, dict[str, dict[str, list[str]]]]:
    """Read and validate a pacman sync database in memory without extracting to disk.

    Enforces size bounds, complete tar framing (no truncated/malformed trailing
    headers), and rejects symlinks, hardlinks, unexpected member types, path
    traversal, and duplicate archive entries before parsing any desc file.
    """
    if not db_path.is_file() or db_path.is_symlink():
        raise Refusal("database file is missing or unsafe")
    if db_path.stat().st_size > MAX_COMPRESSED_DB_BYTES:
        raise Refusal(f"channel database exceeds {MAX_COMPRESSED_DB_BYTES} bytes")
    raw = db_path.read_bytes()
    actual_sha = hashlib.sha256(raw).hexdigest()
    tar_bytes = _decompress_tar_bytes(raw, db_path)
    if not tar_bytes or len(tar_bytes) % 512 != 0:
        raise Refusal("the channel database has truncated tar framing")

    entries: dict[str, dict[str, list[str]]] = {}
    seen_members: set[str] = set()

    try:
        archive = tarfile.open(fileobj=io.BytesIO(tar_bytes), mode="r:", ignore_zeros=False)
    except tarfile.TarError as error:
        raise Refusal(f"the channel database is not a repository database: {error}") from error

    with archive:
        try:
            members = archive.getmembers()
        except tarfile.TarError as error:
            raise Refusal(f"the channel database is not a valid tar archive: {error}") from error
        trailer = tar_bytes[archive.offset:]
        if len(trailer) < 1024 or any(trailer):
            raise Refusal("the channel database has malformed or truncated trailing tar data")
        for member in members:
            normalized = member.name.removeprefix("./").rstrip("/")
            if not normalized:
                continue
            parts = normalized.split("/")
            if (len(parts) not in (1, 2)
                    or any(part in ("", ".", "..") for part in parts)
                    or (len(parts) == 2 and parts[1] not in ("desc", "files"))):
                raise Refusal(f"unexpected member in the channel database: {member.name}")
            if normalized in seen_members:
                raise Refusal(f"duplicate member in the channel database: {normalized}")
            seen_members.add(normalized)
            if len(parts) == 1:
                if not member.isdir():
                    raise Refusal(f"non-directory top-level member in the channel database: {normalized}")
                continue
            if not member.isreg():
                raise Refusal(f"non-regular file in the channel database: {normalized}")
            if parts[1] != "desc":
                continue
            if member.size > MAX_DESC_BYTES:
                raise Refusal(f"channel database entry {normalized} exceeds {MAX_DESC_BYTES} bytes")
            extracted = archive.extractfile(member)
            if extracted is None:
                raise Refusal(f"could not read {normalized} from the channel database")
            try:
                fields = channel_set.desc_fields(extracted.read(MAX_DESC_BYTES + 1).decode("utf-8"))
            except (UnicodeDecodeError, ValueError) as error:
                raise Refusal(f"malformed channel database entry {parts[0]}: {error}") from error
            single: dict[str, str] = {}
            for key in ("NAME", "VERSION", "FILENAME", "SHA256SUM", "CSIZE", "ARCH"):
                values = fields.get(key, [])
                if len(values) != 1:
                    raise Refusal(f"{parts[0]} has no single %{key}%")
                single[key] = values[0]
            if not (channel_set.NAME.fullmatch(single["NAME"])
                    and channel_set.VERSION.fullmatch(single["VERSION"])
                    and parts[0] == f"{single['NAME']}-{single['VERSION']}"
                    and HEX64.fullmatch(single["SHA256SUM"])
                    and single["CSIZE"].isdigit()
                    and channel_set.candidate_set.ARCHIVE.fullmatch(single["FILENAME"])):
                raise Refusal(f"malformed channel database entry {parts[0]}")
            if single["NAME"] in entries:
                raise Refusal(f"the channel database lists {single['NAME']} twice")
            entries[single["NAME"]] = {**fields, **{k: [v] for k, v in single.items()}}
    return actual_sha, entries


def decide(payload_document: object, db_path: Path, trust: Path | None = None) -> dict[str, object]:
    """Decide whether to start mac-release-pipeline.yml for PAYLOAD_DOCUMENT against DB_PATH.

    Raises Refusal on malformed payloads or broken channel databases (missing/refused
    channel packages, below-minimum versions, or untested boot pairs). Returns
    dispatch=False cleanly when the live database no longer serves the requested
    release pair (e.g. superseded by a newer publish).
    """
    validated = validate_payload(payload_document)
    channel = str(validated["channel"])
    release_tag = str(validated["release_tag"])
    expected_pkgver = str(validated["expected_pkgver"])

    trust_dir = trust or channel_set.TRUST
    try:
        policy, lane_cfg = channel_set.load_policy(trust_dir, channel)
    except ValueError as error:
        raise Refusal(str(error)) from error

    actual_sha, entries = read_database_safe(db_path)

    omarchy_entry = entries.get(lane_cfg["runtime_packages"]["omarchy"])
    settings_entry = entries.get(lane_cfg["runtime_packages"]["omarchy-settings"])
    live_omarchy = omarchy_entry["VERSION"][0] if omarchy_entry else ""
    live_settings = settings_entry["VERSION"][0] if settings_entry else ""

    base_result: dict[str, object] = {
        "channel": channel,
        "release_tag": release_tag,
        "final_tag_on_rc": validated["final_tag_on_rc"],
        "database_sha256": actual_sha,
        "payload_database_sha256": validated["database_sha256"],
        "live_omarchy": live_omarchy or None,
        "live_omarchy_settings": live_settings or None,
    }

    if not live_omarchy or not live_settings:
        return {**base_result, "dispatch": False, "reason": "live database is missing omarchy or omarchy-settings"}
    if live_omarchy != live_settings:
        return {**base_result, "dispatch": False,
                "reason": f"live database has mixed runtime versions ({live_omarchy} vs {live_settings})"}
    if pkgver_of(live_omarchy) != expected_pkgver:
        return {**base_result, "dispatch": False,
                "reason": f"live {channel} serves {live_omarchy}, not {release_tag} (superseded or not yet live)"}
    if live_omarchy != validated["omarchy_version"]:
        return {**base_result, "dispatch": False,
                "reason": f"live {channel} serves omarchy {live_omarchy}, payload named {validated['omarchy_version']}"}
    if live_settings != validated["omarchy_settings_version"]:
        return {**base_result, "dispatch": False,
                "reason": (f"live {channel} serves omarchy-settings {live_settings}, "
                           f"payload named {validated['omarchy_settings_version']}")}

    # Verify the full channel set resolves cleanly against policy minimums and boot guards.
    try:
        chosen = channel_set.resolve(entries, policy, lane_cfg)
        channel_set.refuse_untested_boot_pair(chosen, channel)
        minimums = policy.get("minimum_versions", {})
        for _, _, entry in chosen:
            pkg_name = entry["NAME"][0]
            pkg_ver = entry["VERSION"][0]
            minimum = minimums.get(pkg_name)
            if minimum is not None and channel_set.candidate_set.vercmp(pkg_ver, minimum) < 0:
                raise ValueError(f"{pkg_name} {pkg_ver} is below the minimum {minimum}")
    except ValueError as error:
        raise Refusal(f"live {channel} database serves {release_tag} but fails channel policy: {error}") from error

    reason = "live database matches published release pair"
    if actual_sha != validated["database_sha256"]:
        reason = "live database moved after dispatch but still serves the exact published release pair"
    return {**base_result, "dispatch": True, "reason": reason}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)

    validate_cmd = sub.add_parser("validate-payload")
    validate_group = validate_cmd.add_mutually_exclusive_group(required=True)
    validate_group.add_argument("--event-file", type=Path)
    validate_group.add_argument("payload", nargs="?", type=Path)
    validate_cmd.add_argument("--write-payload", type=Path)

    decide_cmd = sub.add_parser("decide")
    decide_cmd.add_argument("--payload", type=Path, required=True)
    decide_cmd.add_argument("--db", type=Path, required=True)

    args = parser.parse_args(argv)
    try:
        if args.command == "validate-payload":
            document = (read_event_payload(args.event_file)
                        if args.event_file is not None
                        else read_strict_json(args.payload))
            validated = validate_payload(document)
            if args.write_payload is not None:
                args.write_payload.write_text(json.dumps(document, indent=2, sort_keys=True) + "\n")
            print(f"channel={validated['channel']}")
            print(f"release_tag={validated['release_tag']}")
            print(f"final_tag_on_rc={'true' if validated['final_tag_on_rc'] else 'false'}")
            print(f"database_sha256={validated['database_sha256']}")
            return 0
        if args.command == "decide":
            result = decide(read_strict_json(args.payload), args.db)
            print(json.dumps(result, indent=2, sort_keys=True))
            return 0
    except Refusal as error:
        print(f"::error::{escape_annotation(str(error))}", file=sys.stderr)
        return 1
    return 64


if __name__ == "__main__":
    raise SystemExit(main())
