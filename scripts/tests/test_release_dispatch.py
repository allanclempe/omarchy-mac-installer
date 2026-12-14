#!/usr/bin/env python3
"""Tests for scripts/release_dispatch.py and .github/workflows/release-dispatch.yml."""
from __future__ import annotations

import hashlib
import importlib.util
import io
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / ".github" / "workflows" / "release-dispatch.yml"


def load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


dispatch = load("release_dispatch", ROOT / "scripts" / "release_dispatch.py")
pipeline_tests = load("test_release_pipeline", ROOT / "scripts" / "tests" / "test_release_pipeline.py")


def make_channel_db(directory: Path, lane: str, versions: dict[str, str],
                    omit: tuple[str, ...] = ()) -> tuple[Path, str]:
    """Write a minimal pacman sync db satisfying channel_set.read_database for LANE."""
    policy, lane_cfg = dispatch.channel_set.load_policy(lane=lane)
    loader = lane_cfg["boot_loader"]
    packages: dict[str, tuple[str, str]] = {}
    for _, name in lane_cfg["runtime_packages"].items():
        default = "20260921-10" if name == "omarchy-mac-boot" else "4.6.0rc2-1"
        packages[name] = (versions.get(name, default), "aarch64")
    for name in dispatch.channel_set.candidate_set.boot_packages(policy, loader):
        defaults = {
            "linux-aurora": "7.3.0.aurora2-2",
            "linux-aurora-headers": "7.3.0.aurora2-2",
            "aura": "1.0.0b18.r20261203-2",
            "m1n1-aurora": "1.6.1.aurora23-1",
            "limine-mkinitcpio-hook": "1.39.0-2",
        }
        packages[name] = (versions.get(name, defaults.get(name, "1.0-1")), "aarch64")
    for name in policy.get("support_packages", []):
        packages[name] = (versions.get(name, "1.0-1"), "aarch64")
    stage1 = dispatch.channel_set.candidate_set.stage1_only(loader)
    if stage1:
        packages[stage1] = (versions.get(stage1, "1.6.1.aurora23-1"), "aarch64")
    for name in omit:
        packages.pop(name, None)

    db_path = directory / f"{lane}-omarchy.db"
    with tarfile.open(db_path, "w:gz") as archive:
        for name, (version, arch) in sorted(packages.items()):
            filename = f"{name}-{version}-{arch}.pkg.tar.zst"
            desc = (
                f"%FILENAME%\n{filename}\n\n"
                f"%NAME%\n{name}\n\n"
                f"%VERSION%\n{version}\n\n"
                f"%ARCH%\n{arch}\n\n"
                f"%CSIZE%\n123\n\n"
                f"%SHA256SUM%\n{'a' * 64}\n\n"
            ).encode()
            info = tarfile.TarInfo(f"{name}-{version}/desc")
            info.size = len(desc)
            archive.addfile(info, io.BytesIO(desc))
    return db_path, hashlib.sha256(db_path.read_bytes()).hexdigest()


def payload(channel: str = "rc", release_tag: str = "v4.6.0-rc2", final_tag_on_rc: bool = False,
            omarchy_version: str | None = "4.6.0rc2-1", settings_version: str | None = "4.6.0rc2-1",
            database_sha256: str | None = "b" * 64, **extra) -> dict[str, object]:
    doc: dict[str, object] = {
        "schema": 1,
        "channel": channel,
        "arch": "aarch64",
        "release_tag": release_tag,
        "final_tag_on_rc": final_tag_on_rc,
    }
    if omarchy_version is not None:
        doc["omarchy_version"] = omarchy_version
    if settings_version is not None:
        doc["omarchy_settings_version"] = settings_version
    if database_sha256 is not None:
        doc["database_sha256"] = database_sha256
    doc.update(extra)
    return doc


class PayloadValidationTests(unittest.TestCase):
    def test_valid_rc_final_on_rc_and_stable_payloads_pass(self) -> None:
        rc = dispatch.validate_payload(payload())
        self.assertEqual((rc["channel"], rc["release_tag"], rc["final_tag_on_rc"], rc["expected_pkgver"]),
                         ("rc", "v4.6.0-rc2", False, "4.6.0rc2"))

        rc_final = dispatch.validate_payload(payload(
            channel="rc", release_tag="v4.6.0", final_tag_on_rc=True,
            omarchy_version="4.6.0-1", settings_version="4.6.0-1",
        ))
        self.assertEqual((rc_final["channel"], rc_final["release_tag"], rc_final["final_tag_on_rc"],
                          rc_final["expected_pkgver"]), ("rc", "v4.6.0", True, "4.6.0"))

        stable = dispatch.validate_payload(payload(
            channel="stable", release_tag="v4.6.0", final_tag_on_rc=False,
            omarchy_version="4.6.0-1", settings_version="4.6.0-1", database_sha256="c" * 64,
        ))
        self.assertEqual((stable["channel"], stable["release_tag"], stable["final_tag_on_rc"],
                          stable["database_sha256"]), ("stable", "v4.6.0", False, "c" * 64))

    def test_malformed_or_inconsistent_payloads_are_refused(self) -> None:
        cases = [
            ("not a dict", []),
            ("bad schema", payload(schema=2)),
            ("bool schema", payload(schema=True)),
            ("edge channel", payload(channel="edge")),
            ("x86 arch", payload(arch="x86_64")),
            ("rc tag on stable", payload(channel="stable", release_tag="v4.6.0-rc2", final_tag_on_rc=False)),
            ("final_tag_on_rc on stable", payload(channel="stable", release_tag="v4.6.0", final_tag_on_rc=True,
                                                  omarchy_version="4.6.0-1", settings_version="4.6.0-1")),
            ("rc tag with final_tag_on_rc true", payload(channel="rc", release_tag="v4.6.0-rc2", final_tag_on_rc=True)),
            ("final tag on rc with final_tag_on_rc false", payload(channel="rc", release_tag="v4.6.0",
                                                                   final_tag_on_rc=False, omarchy_version="4.6.0-1",
                                                                   settings_version="4.6.0-1")),
            ("non-bool final_tag_on_rc", payload(final_tag_on_rc="false")),
            ("shell metachar tag", payload(release_tag="v4.6.0-rc2;id")),
            ("missing db sha", payload(database_sha256=None)),
            ("bad db sha", payload(database_sha256="not-hex")),
            ("missing omarchy_version", payload(omarchy_version=None)),
            ("missing settings_version", payload(settings_version=None)),
            ("mismatched versions", payload(omarchy_version="4.6.0rc2-1", settings_version="4.6.0rc1-1")),
            ("version does not match tag", payload(release_tag="v4.6.0-rc2", omarchy_version="4.6.0rc1-1",
                                                   settings_version="4.6.0rc1-1")),
            ("bad version syntax", payload(omarchy_version="4.6.0rc2;id", settings_version="4.6.0rc2;id")),
        ]
        for label, bad in cases:
            with self.subTest(label), self.assertRaises(dispatch.Refusal):
                dispatch.validate_payload(bad)

    def test_duplicate_json_keys_in_event_file_are_refused(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "event.json"
            path.write_text('{"client_payload": {"schema": 1, "channel": "rc", "channel": "stable"}}')
            result = subprocess.run(
                [sys.executable, "-I", str(ROOT / "scripts" / "release_dispatch.py"),
                 "validate-payload", "--event-file", str(path)],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(result.returncode, 1)
            self.assertIn("repeats key", result.stderr)

    def test_error_annotations_escape_newlines(self) -> None:
        self.assertEqual(dispatch.escape_annotation("bad\n::set-env::x%1\r"), "bad%0A::set-env::x%251%0D")
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "event.json"
            path.write_text(json.dumps({"client_payload": payload(release_tag="v4.6.0-rc2\n::warning::injected")}))
            result = subprocess.run(
                [sys.executable, "-I", str(ROOT / "scripts" / "release_dispatch.py"),
                 "validate-payload", "--event-file", str(path)],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(result.returncode, 1)
            self.assertEqual(len(result.stderr.splitlines()), 1)
            self.assertNotIn("injected", result.stderr)


class DecideTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="omarchy-release-dispatch-"))
        self.addCleanup(shutil.rmtree, self.tmp)

    def test_matching_rc_and_stable_databases_dispatch(self) -> None:
        rc_db, rc_sha = make_channel_db(self.tmp, "rc", {
            "omarchy": "4.6.0rc2-1", "omarchy-settings": "4.6.0rc2-1",
        })
        decision = dispatch.decide(payload(database_sha256=rc_sha), rc_db)
        self.assertTrue(decision["dispatch"], decision)
        self.assertEqual(decision["database_sha256"], rc_sha)

        stable_db, stable_sha = make_channel_db(self.tmp, "stable", {
            "omarchy": "4.6.0-1", "omarchy-settings": "4.6.0-1",
        })
        stable_decision = dispatch.decide(
            payload(channel="stable", release_tag="v4.6.0", final_tag_on_rc=False,
                    omarchy_version="4.6.0-1", settings_version="4.6.0-1", database_sha256=stable_sha),
            stable_db,
        )
        self.assertTrue(stable_decision["dispatch"], stable_decision)

    def test_moved_db_still_dispatches_when_release_pair_matches(self) -> None:
        rc_db, _ = make_channel_db(self.tmp, "rc", {
            "omarchy": "4.6.0rc2-1", "omarchy-settings": "4.6.0rc2-1",
        })
        decision = dispatch.decide(payload(database_sha256="0" * 64), rc_db)
        self.assertTrue(decision["dispatch"], decision)
        self.assertIn("moved after dispatch", str(decision["reason"]))

    def test_superseded_or_mismatched_live_database_skips_cleanly(self) -> None:
        rc3_db, _ = make_channel_db(self.tmp, "rc", {
            "omarchy": "4.6.0rc3-1", "omarchy-settings": "4.6.0rc3-1",
        })
        stale = dispatch.decide(payload(release_tag="v4.6.0-rc2", omarchy_version="4.6.0rc2-1",
                                        settings_version="4.6.0rc2-1"), rc3_db)
        self.assertFalse(stale["dispatch"])
        self.assertIn("4.6.0rc3-1", str(stale["reason"]))

        mixed_db, _ = make_channel_db(self.tmp, "rc", {
            "omarchy": "4.6.0rc2-1", "omarchy-settings": "4.6.0rc1-1",
        })
        mixed = dispatch.decide(payload(), mixed_db)
        self.assertFalse(mixed["dispatch"])
        self.assertIn("mixed runtime versions", str(mixed["reason"]))

        pkgrel_db, _ = make_channel_db(self.tmp, "rc", {
            "omarchy": "4.6.0rc2-2", "omarchy-settings": "4.6.0rc2-2",
        })
        older_pkgrel = dispatch.decide(payload(omarchy_version="4.6.0rc2-1", settings_version="4.6.0rc2-1"), pkgrel_db)
        self.assertFalse(older_pkgrel["dispatch"])
        self.assertIn("payload named 4.6.0rc2-1", str(older_pkgrel["reason"]))

    def test_broken_channel_policy_or_below_minimum_version_fails_closed(self) -> None:
        broken_db, _ = make_channel_db(self.tmp, "rc", {
            "omarchy": "4.6.0rc2-1", "omarchy-settings": "4.6.0rc2-1",
        }, omit=("uboot-aurora",))
        with self.assertRaisesRegex(dispatch.Refusal, "fails channel policy.*uboot-aurora"):
            dispatch.decide(payload(), broken_db)

        old_boot_db, _ = make_channel_db(self.tmp, "rc", {
            "omarchy": "4.6.0rc2-1", "omarchy-settings": "4.6.0rc2-1",
            "omarchy-mac-boot": "20260101-1",
        })
        with self.assertRaisesRegex(dispatch.Refusal, "below the minimum"):
            dispatch.decide(payload(), old_boot_db)

    def test_unsafe_database_archives_are_refused(self) -> None:
        symlink_db = self.tmp / "symlink.db"
        with tarfile.open(symlink_db, "w:gz") as archive:
            link = tarfile.TarInfo("omarchy-4.6.0rc2-1/desc")
            link.type = tarfile.SYMTYPE
            link.linkname = "/etc/passwd"
            archive.addfile(link)
        with self.assertRaisesRegex(dispatch.Refusal, "non-regular file"):
            dispatch.read_database_safe(symlink_db)

        dup_db = self.tmp / "dup.db"
        desc = b"%FILENAME%\na-1-1-aarch64.pkg.tar.zst\n\n%NAME%\na\n\n%VERSION%\n1-1\n\n%ARCH%\naarch64\n\n%CSIZE%\n1\n\n%SHA256SUM%\n" + b"a" * 64 + b"\n"
        with tarfile.open(dup_db, "w:gz") as archive:
            for _ in range(2):
                info = tarfile.TarInfo("a-1-1/desc")
                info.size = len(desc)
                archive.addfile(info, io.BytesIO(desc))
        with self.assertRaisesRegex(dispatch.Refusal, "duplicate member"):
            dispatch.read_database_safe(dup_db)

        # Appending non-zero garbage after a valid member (which Python 3.12 tarfile.getmembers()
        # can silently stop before) must be refused.
        good_tar = io.BytesIO()
        with tarfile.open(fileobj=good_tar, mode="w:") as archive:
            info = tarfile.TarInfo("a-1-1/desc")
            info.size = len(desc)
            archive.addfile(info, io.BytesIO(desc))
        corrupt_tar = self.tmp / "corrupt-trailer.db"
        corrupt_tar.write_bytes(good_tar.getvalue()[:1024] + b"X" * 512 + b"\x00" * 512)
        with self.assertRaisesRegex(dispatch.Refusal, "malformed or truncated|valid tar"):
            dispatch.read_database_safe(corrupt_tar)

        truncated_tar = self.tmp / "truncated.db"
        truncated_tar.write_bytes(good_tar.getvalue()[:1024])
        with self.assertRaisesRegex(dispatch.Refusal, "malformed or truncated"):
            dispatch.read_database_safe(truncated_tar)

        # Standard tar EOF requires two consecutive 512-byte zero blocks (1024 bytes).
        one_zero_block = self.tmp / "one-zero-block.db"
        one_zero_block.write_bytes(good_tar.getvalue()[:1024] + b"\x00" * 512)
        with self.assertRaisesRegex(dispatch.Refusal, "malformed or truncated"):
            dispatch.read_database_safe(one_zero_block)

    def test_cli_validate_payload_from_event_file_prints_github_output_lines(self) -> None:
        event_path = self.tmp / "event.json"
        written = self.tmp / "written.json"
        event_path.write_text(json.dumps({"client_payload": payload(
            channel="rc", release_tag="v4.6.0", final_tag_on_rc=True,
            omarchy_version="4.6.0-1", settings_version="4.6.0-1", database_sha256="c" * 64,
        )}))
        result = subprocess.run(
            [sys.executable, "-I", str(ROOT / "scripts" / "release_dispatch.py"),
             "validate-payload", "--event-file", str(event_path), "--write-payload", str(written)],
            capture_output=True, text=True, check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [
            "channel=rc",
            "release_tag=v4.6.0",
            "final_tag_on_rc=true",
            f"database_sha256={'c' * 64}",
        ])
        self.assertEqual(json.loads(written.read_text())["release_tag"], "v4.6.0")


class WorkflowTests(unittest.TestCase):
    def test_release_dispatch_workflow_stays_separate_and_privilege_split(self) -> None:
        text = WORKFLOW.read_text()
        self.assertIn("types: [release-mac-published]", text)
        self.assertIn("\npermissions: {}\n", text)
        self.assertNotIn("github.event.client_payload", text)
        self.assertIn("--event-file \"$GITHUB_EVENT_PATH\"", text)
        self.assertIn("python3 -I scripts/release_dispatch.py validate-payload", text)
        self.assertIn("python3 -I scripts/release_dispatch.py decide", text)
        self.assertIn('gh workflow run mac-release-pipeline.yml --repo "$REPOSITORY" --ref "$DEFAULT_BRANCH" "${args[@]}"', text)
        self.assertNotIn("-f host=", text)
        self.assertNotRegex(text, r"gh workflow run mac-image\.yml")

        wf_jobs = pipeline_tests.jobs(WORKFLOW)
        self.assertEqual(list(wf_jobs), ["verify", "start"])
        self.assertNotIn("actions: write", wf_jobs["verify"])
        self.assertIn("actions: write", wf_jobs["start"])
        self.assertEqual(pipeline_tests.field(wf_jobs["start"], "needs"), "verify")
        self.assertIn("needs.verify.outputs.dispatch == 'true'", wf_jobs["start"])
        for job_name in ("verify", "start"):
            self.assertIn("github.repository == 'omacom/omarchy-mac-installer'", wf_jobs[job_name])

        # Downstream mac-release-pipeline.yml scopes build concurrency per lane (rather than
        # holding a workflow-level lock while waiting on catalog-release approval) so rc, stable
        # and edge never block or cancel each other's pending runs.
        pipeline_path = ROOT / ".github" / "workflows" / "mac-release-pipeline.yml"
        self.assertNotRegex("\n".join(pipeline_tests.lines(pipeline_path)), r"""(?m)^["']?concurrency["']?\s*:""")
        build_job = pipeline_tests.jobs(pipeline_path)["build"]
        self.assertIn(
            "group: mac-release-pipeline-build-${{ needs.plan.outputs.lane }}${{ inputs.dry-run && format('-dryrun-{0}', github.run_id) || '' }}",
            build_job,
        )
        self.assertIn("cancel-in-progress: false", build_job)


if __name__ == "__main__":
    unittest.main()
