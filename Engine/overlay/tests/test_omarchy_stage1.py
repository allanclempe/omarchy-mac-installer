# SPDX-License-Identifier: MIT
import os
from pathlib import Path
import stat
from types import SimpleNamespace
import sys
import tempfile
import unittest


sys.path.insert(
    0,
    str(Path(__file__).resolve().parents[1] / "src"),
)

from omarchy_contract import Journal  # noqa: E402
from omarchy_stage1 import (  # noqa: E402
    AmbiguousMutationState,
    Stage1Error,
    retry_recovery_authorization,
    run_stage1,
    validate_stage1_resume,
)


class Stage1CoordinatorTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.path = Path(self.temporary.name) / "engine.jsonl"
        self.journal = self._planned_journal()
        self.plan = SimpleNamespace(
            plan_digest=self.journal.plan_digest,
        )

    def tearDown(self):
        self.temporary.cleanup()

    def test_stage1_runs_mutations_under_the_standard_umask(self):
        # The helper starts the engine with umask 077; the stub and ESP it
        # creates must still be world-readable or later unprivileged
        # enumeration of the existing install fails.
        import os

        seen = {}

        class UmaskAdapter:
            def __getattr__(self, name):
                def operation(plan):
                    current = os.umask(0)
                    os.umask(current)
                    seen[name] = current
                    return b"evidence"

                return operation

        previous = os.umask(0o077)
        try:
            run_stage1(self.plan, self.journal, UmaskAdapter())
        finally:
            os.umask(previous)
        self.assertEqual(len(seen), 3)
        self.assertEqual({0o022}, set(seen.values()))

    def test_fresh_stage1_runs_ordered_mutations_and_completes(self):
        adapter = RecordingStage1Adapter()

        outcome = run_stage1(self.plan, self.journal, adapter)

        self.assertEqual(outcome, "awaiting_recovery")
        self.assertEqual(
            adapter.calls,
            [
                "prepare_target",
                "install_stub_and_esp",
                "prepare_recovery_handoff",
            ],
        )
        self.assertEqual(
            list(self.journal.checkpoints),
            [
                "apfs-target-prepared",
                "stub-and-esp-installed",
                "recovery-handoff-prepared",
            ],
        )
        self.assertEqual(
            self.journal.completion_outcome,
            "awaiting_recovery",
        )

    def test_adapter_receives_the_journals_receipt_store(self):
        class ReceiptAdapter(RecordingStage1Adapter):
            def bind_receipts(self, store):
                self.store = store

            def install_stub_and_esp(self, plan):
                self.store("partitions", b'{"partitions":[]}')
                return super().install_stub_and_esp(plan)

        run_stage1(self.plan, self.journal, ReceiptAdapter())
        self.assertEqual(
            Path(str(self.path) + ".partitions.receipt").read_bytes(),
            b'{"partitions":[]}',
        )

    def test_completed_stage1_retry_performs_no_mutation(self):
        first = RecordingStage1Adapter()
        run_stage1(self.plan, self.journal, first)
        resumed = Journal(str(self.path))
        second = RecordingStage1Adapter()

        outcome = run_stage1(self.plan, resumed, second)

        self.assertEqual(outcome, "awaiting_recovery")
        self.assertEqual(second.calls, [])

    def test_crash_after_intent_fails_closed_on_retry(self):
        crashing = RecordingStage1Adapter(
            failure="install_stub_and_esp",
        )
        with self.assertRaisesRegex(RuntimeError, "synthetic crash"):
            run_stage1(self.plan, self.journal, crashing)
        resumed = Journal(str(self.path))
        retry = RecordingStage1Adapter()

        with self.assertRaisesRegex(
            AmbiguousMutationState,
            "stub_and_esp_started has no completion checkpoint",
        ):
            run_stage1(self.plan, resumed, retry)

        self.assertEqual(retry.calls, [])
        self.assertIn(
            "apfs-target-prepared",
            resumed.checkpoints,
        )
        self.assertNotIn(
            "stub-and-esp-installed",
            resumed.checkpoints,
        )

    def test_recovery_handoff_can_retry_after_authentication_failure(self):
        crashing = RecordingStage1Adapter(
            failure="prepare_recovery_handoff",
        )
        with self.assertRaisesRegex(RuntimeError, "synthetic crash"):
            run_stage1(self.plan, self.journal, crashing)
        resumed = Journal(str(self.path))
        retry = RecordingStage1Adapter()

        outcome = run_stage1(self.plan, resumed, retry)

        self.assertEqual(outcome, "awaiting_recovery")
        self.assertEqual(retry.calls, ["prepare_recovery_handoff"])
        self.assertEqual(
            resumed.completion_outcome,
            "awaiting_recovery",
        )

    def test_explicit_recovery_retry_validates_checkpoint_then_runs_bless_only(self):
        target_evidence = b'{"partition_identifier":"disk0s4"}'
        installed_evidence = b'{"populated_partitions":["disk0s5"]}'
        self.journal.event("apfs_preparation_started")
        self.journal.checkpoint(
            "apfs-target-prepared",
            "apfs_preparation",
            target_evidence,
        )
        self.journal.event("stub_and_esp_started")
        self.journal.checkpoint(
            "stub-and-esp-installed",
            "stub_and_esp",
            installed_evidence,
        )
        self.journal.event("recovery_handoff_started")
        adapter = RecordingStage1Adapter()

        outcome = retry_recovery_authorization(
            self.plan,
            self.journal,
            adapter,
        )

        self.assertEqual(outcome, "awaiting_recovery")
        self.assertEqual(
            adapter.calls,
            ["validate_installed_checkpoint", "prepare_recovery_handoff"],
        )
        self.assertEqual(
            adapter.validated_evidence,
            (target_evidence, installed_evidence),
        )

    def test_explicit_recovery_retry_rejects_incomplete_stage_one(self):
        adapter = RecordingStage1Adapter()

        with self.assertRaisesRegex(
            Stage1Error,
            "Recovery retry requires completed stage-one installation",
        ):
            retry_recovery_authorization(
                self.plan,
                self.journal,
                adapter,
            )

        self.assertEqual(adapter.calls, [])

    def test_invalid_adapter_evidence_stops_before_checkpoint(self):
        adapter = RecordingStage1Adapter(
            invalid_evidence="prepare_target",
        )

        with self.assertRaisesRegex(
            Stage1Error,
            "prepare_target returned invalid evidence",
        ):
            run_stage1(self.plan, self.journal, adapter)

        self.assertEqual(adapter.calls, ["prepare_target"])
        self.assertTrue(
            self.journal.has_event("apfs_preparation_started")
        )
        self.assertFalse(
            self.journal.has_checkpoint("apfs_preparation")
        )

    def test_mismatched_journal_plan_is_rejected_before_adapter(self):
        adapter = RecordingStage1Adapter()
        wrong = SimpleNamespace(plan_digest="a" * 64)

        with self.assertRaisesRegex(
            Stage1Error,
            "journal plan does not match admitted plan",
        ):
            run_stage1(wrong, self.journal, adapter)

        self.assertEqual(adapter.calls, [])

    def test_resume_validation_does_not_require_an_adapter(self):
        self.assertIsNone(
            validate_stage1_resume(self.plan, self.journal)
        )

    def test_preflight_stage_failure_leaves_three_read_only_lines(self):
        class FailingPreflightAdapter(RecordingStage1Adapter):
            def preflight_stage(self, stage_name, plan):
                self.calls.append(f"preflight:{stage_name}")
                if stage_name == "prepare_target":
                    raise RuntimeError("trapped APFS container")

        adapter = FailingPreflightAdapter()
        with self.assertRaisesRegex(RuntimeError, "trapped APFS container"):
            run_stage1(self.plan, self.journal, adapter)

        self.assertEqual(adapter.calls, ["preflight:prepare_target"])
        reopened = Journal(str(self.path))
        self.assertEqual(
            [record["type"] for record in reopened.records],
            ["inspection", "inventory", "plan"],
        )
        self.assertEqual(reopened.events, set())

    def test_slots_only_getattr_legacy_adapter_does_not_fail_preflight_discovery(self):
        class SlotsOnlyAdapter:
            __slots__ = ("calls",)

            def __init__(self):
                self.calls = []

            def __getattr__(self, name):
                raise RuntimeError(f"unexpected lookup: {name}")

            def prepare_target(self, plan):
                self.calls.append("prepare_target")
                return b"target"

            def install_stub_and_esp(self, plan):
                self.calls.append("install_stub_and_esp")
                return b"installed"

            def prepare_recovery_handoff(self, plan):
                self.calls.append("prepare_recovery_handoff")
                return b"recovery"

        adapter = SlotsOnlyAdapter()
        outcome = run_stage1(self.plan, self.journal, adapter)
        self.assertEqual(outcome, "awaiting_recovery")
        self.assertEqual(
            adapter.calls,
            ["prepare_target", "install_stub_and_esp", "prepare_recovery_handoff"],
        )

    def test_clean_abort_rolls_back_apfs_event_atomically_and_allows_clean_retry(self):
        class CleanAbortAdapter(RecordingStage1Adapter):
            def __init__(self, fail_once=True):
                super().__init__()
                self.fail_once = fail_once
                self._clean_abort = False

            def prepare_target(self, plan):
                self.calls.append("prepare_target")
                if self.fail_once:
                    self.fail_once = False
                    self._clean_abort = True
                    raise RuntimeError("diskutil refused resize")
                return b"target-evidence"

            def consume_clean_abort(self, stage_name, plan):
                result = self._clean_abort and stage_name == "prepare_target"
                self._clean_abort = False
                return result

        adapter = CleanAbortAdapter(fail_once=True)
        with self.assertRaisesRegex(RuntimeError, "diskutil refused resize"):
            run_stage1(self.plan, self.journal, adapter)

        # In-memory and on-disk journal both rolled back cleanly to 3 read-only lines
        # with strict 0o600 permissions and no leftover temp files.
        self.assertEqual(self.journal.events, set())
        self.assertEqual(len(self.journal.records), 3)
        mode = stat.S_IMODE(os.stat(self.path).st_mode)
        self.assertEqual(mode, 0o600)
        self.assertEqual(
            [p.name for p in self.path.parent.iterdir()],
            [self.path.name],
        )

        reopened = Journal(str(self.path))
        self.assertEqual(
            [record["type"] for record in reopened.records],
            ["inspection", "inventory", "plan"],
        )

        # Same-size retry completes cleanly with exact 10-line transcript.
        outcome = run_stage1(self.plan, reopened, adapter)
        self.assertEqual(outcome, "awaiting_recovery")
        final = Journal(str(self.path))
        self.assertEqual(len(final.records), 10)
        self.assertEqual(final.completion_outcome, "awaiting_recovery")

    def test_non_clean_abort_and_replace_and_unsafe_file_fail_closed(self):
        # 1. Unclean abort keeps apfs_preparation_started -> retry raises AmbiguousMutationState.
        class UncleanAbortAdapter(RecordingStage1Adapter):
            def prepare_target(self, plan):
                raise RuntimeError("partial failure")

            def consume_clean_abort(self, stage_name, plan):
                return False

        with self.assertRaisesRegex(RuntimeError, "partial failure"):
            run_stage1(self.plan, self.journal, UncleanAbortAdapter())
        reopened = Journal(str(self.path))
        self.assertEqual(reopened.events, {"apfs_preparation_started"})
        with self.assertRaises(AmbiguousMutationState):
            run_stage1(self.plan, reopened, RecordingStage1Adapter())

        # 2. Replace plan (existing-install-removed already committed) NEVER rolls back.
        replace_path = self.path.parent / "replace.jsonl"
        replace_journal = Journal(str(replace_path))
        replace_journal.inspection("apple,j314s", "supported")
        replace_candidate = {
            "kind": "replace",
            "source_identifier": "disk0s4",
            "offset_bytes": 447_750_000_000,
            "length_bytes": 100 * 1024**3,
            "minimum_install_bytes": 64 * 1024**3,
            "minimum_container_bytes": 0,
            "identity_digest": "sha256:" + "1" * 64,
        }
        replace_layout = replace_journal.inventory("disk0", [replace_candidate])
        replace_digest = replace_journal.plan(
            device_identifier="apple,j314s",
            layout_digest=replace_layout,
            candidate_kind="replace",
            source_identifier="disk0s4",
            requested_length_bytes=100 * 1024**3,
            engine_version="v0.9.0-omarchy.2",
            engine_digest="sha256:" + "d" * 64,
            metadata_digest="sha256:" + "e" * 64,
            payload_digest="sha256:" + "f" * 64,
            required_human_steps=[
                "enterOneTrueRecovery",
                "authenticateMachineOwner",
            ],
        )
        replace_plan = SimpleNamespace(
            plan_digest=replace_digest,
            candidate_kind="replace",
        )

        class ReplaceAbortAdapter(RecordingStage1Adapter):
            def remove_existing_install(self, plan):
                return b"removed"

            def prepare_target(self, plan):
                raise RuntimeError("addPartition failed")

            def consume_clean_abort(self, stage_name, plan):
                return True

        with self.assertRaisesRegex(RuntimeError, "addPartition failed"):
            run_stage1(replace_plan, replace_journal, ReplaceAbortAdapter())
        reopened_replace = Journal(str(replace_path))
        self.assertIn("apfs_preparation_started", reopened_replace.events)
        self.assertIn("existing-install-removed", reopened_replace.checkpoints)

        # 3. Group-readable journal refuses rollback (leaves 4-line journal untouched).
        unsafe_path = self.path.parent / "unsafe.jsonl"
        unsafe_journal = Journal(str(unsafe_path))
        unsafe_journal.inspection("apple,j314s", "supported")
        unsafe_layout = unsafe_journal.inventory(
            "disk0",
            [
                {
                    "kind": "free",
                    "source_identifier": "disk0s3",
                    "offset_bytes": 447_750_000_000,
                    "length_bytes": 100 * 1024**3,
                    "minimum_install_bytes": 64 * 1024**3,
                    "minimum_container_bytes": 0,
                }
            ],
        )
        unsafe_digest = unsafe_journal.plan(
            device_identifier="apple,j314s",
            layout_digest=unsafe_layout,
            candidate_kind="free",
            source_identifier="disk0s3",
            requested_length_bytes=80 * 1024**3,
            engine_version="v0.9.0-omarchy.2",
            engine_digest="sha256:" + "d" * 64,
            metadata_digest="sha256:" + "e" * 64,
            payload_digest="sha256:" + "f" * 64,
            required_human_steps=[
                "enterOneTrueRecovery",
                "authenticateMachineOwner",
            ],
        )
        unsafe_plan = SimpleNamespace(plan_digest=unsafe_digest, candidate_kind="free")

        class AlwaysCleanAbortAdapter(RecordingStage1Adapter):
            def prepare_target(self, plan):
                os.chmod(unsafe_path, 0o640)
                raise RuntimeError("abort with group-readable journal")

            def consume_clean_abort(self, stage_name, plan):
                return True

        with self.assertRaisesRegex(RuntimeError, "abort with group-readable journal"):
            run_stage1(unsafe_plan, unsafe_journal, AlwaysCleanAbortAdapter())
        self.assertEqual(len(unsafe_journal.records), 4)
        self.assertIn("apfs_preparation_started", unsafe_journal.events)

    def test_rollback_preserves_raw_bytes_and_handles_boundary_faults(self):
        import json
        from unittest.mock import patch
        from omarchy_stage1 import _rollback_uncommitted_event

        # 1. Non-canonical JSON formatting on lines 1-3 is preserved byte-for-byte.
        raw_path = self.path.parent / "noncanonical.jsonl"
        seed = Journal(str(raw_path))
        seed.inspection("apple,j314s", "supported")
        layout = seed.inventory(
            "disk0",
            [
                {
                    "kind": "free",
                    "source_identifier": "disk0s3",
                    "offset_bytes": 447_750_000_000,
                    "length_bytes": 100 * 1024**3,
                    "minimum_install_bytes": 64 * 1024**3,
                    "minimum_container_bytes": 0,
                }
            ],
        )
        seed.plan(
            device_identifier="apple,j314s",
            layout_digest=layout,
            candidate_kind="free",
            source_identifier="disk0s3",
            requested_length_bytes=80 * 1024**3,
            engine_version="v0.9.0-omarchy.2",
            engine_digest="sha256:" + "d" * 64,
            metadata_digest="sha256:" + "e" * 64,
            payload_digest="sha256:" + "f" * 64,
            required_human_steps=[
                "enterOneTrueRecovery",
                "authenticateMachineOwner",
            ],
        )
        noncanonical_prefix = b"".join(
            json.dumps(rec, separators=(", ", " : "), sort_keys=False).encode("utf-8")
            + b"\n"
            for rec in seed.records
        )
        raw_path.write_bytes(noncanonical_prefix)
        os.chmod(raw_path, 0o600)
        reloaded = Journal(str(raw_path))
        reloaded.event("apfs_preparation_started")
        self.assertEqual(
            _rollback_uncommitted_event(reloaded, "apfs_preparation_started"),
            "rolled_back",
        )
        self.assertEqual(raw_path.read_bytes(), noncanonical_prefix)
        self.assertEqual(len(reloaded.records), 3)
        self.assertEqual(reloaded.events, set())

        # 2. Failed O_EXCL temp creation (EEXIST) MUST NOT unlink the colliding path.
        eexist_journal = Journal(str(raw_path))
        eexist_journal.event("apfs_preparation_started")
        real_open = os.open
        unlink_calls = []

        def fail_excl_open(path, flags, mode=0o777, *args, **kwargs):
            if flags & os.O_EXCL:
                raise FileExistsError(17, "File exists", path)
            return real_open(path, flags, mode, *args, **kwargs)

        def record_unlink(path, *args, **kwargs):
            unlink_calls.append(path)
            raise AssertionError(f"unexpected unlink of {path}")

        with patch("omarchy_stage1.os.open", side_effect=fail_excl_open), patch(
            "omarchy_stage1.os.unlink", side_effect=record_unlink
        ):
            result = _rollback_uncommitted_event(
                eexist_journal, "apfs_preparation_started"
            )
        self.assertEqual(result, "not_rolled_back")
        self.assertEqual(unlink_calls, [])
        self.assertEqual(len(eexist_journal.records), 4)
        self.assertIn("apfs_preparation_started", eexist_journal.events)

        # 3. Pre-rename failure (os.replace raises OSError) cleans up the temp file
        #    and leaves both disk and memory at 4 records.
        with patch("omarchy_stage1.os.replace", side_effect=OSError("rename failed")):
            result = _rollback_uncommitted_event(
                eexist_journal, "apfs_preparation_started"
            )
        self.assertEqual(result, "not_rolled_back")
        self.assertEqual(len(eexist_journal.records), 4)
        self.assertIn("apfs_preparation_started", eexist_journal.events)
        self.assertEqual(len(Journal(str(raw_path)).records), 4)
        self.assertEqual(
            [p.name for p in raw_path.parent.iterdir() if ".rollback." in p.name],
            [],
        )

        # 4. Post-rename directory fsync failure STILL updates in-memory state so
        #    memory and published disk stay synchronized and returns distinct status.
        real_fsync = os.fsync
        fsync_count = 0

        def fail_second_fsync(fd):
            nonlocal fsync_count
            fsync_count += 1
            if fsync_count == 2:
                raise OSError("dir fsync failed")
            return real_fsync(fd)

        with patch("omarchy_stage1.os.fsync", side_effect=fail_second_fsync):
            result = _rollback_uncommitted_event(
                eexist_journal, "apfs_preparation_started"
            )
        self.assertEqual(result, "rolled_back_unflushed_dir")
        self.assertEqual(len(eexist_journal.records), 3)
        self.assertEqual(eexist_journal.events, set())
        self.assertEqual(len(Journal(str(raw_path)).records), 3)
        self.assertEqual(raw_path.read_bytes(), noncanonical_prefix)

    def _planned_journal(self):
        journal = Journal(str(self.path))
        journal.inspection("apple,j314s", "supported")
        candidate = {
            "kind": "free",
            "source_identifier": "disk0s3",
            "offset_bytes": 447_750_000_000,
            "length_bytes": 100 * 1024**3,
            "minimum_install_bytes": 64 * 1024**3,
            "minimum_container_bytes": 0,
        }
        layout = journal.inventory("disk0", [candidate])
        journal.plan(
            device_identifier="apple,j314s",
            layout_digest=layout,
            candidate_kind="free",
            source_identifier="disk0s3",
            requested_length_bytes=80 * 1024**3,
            engine_version="v0.9.0-omarchy.2",
            engine_digest="sha256:" + "d" * 64,
            metadata_digest="sha256:" + "e" * 64,
            payload_digest="sha256:" + "f" * 64,
            required_human_steps=[
                "enterOneTrueRecovery",
                "authenticateMachineOwner",
            ],
        )
        return journal


class RecordingStage1Adapter:
    def __init__(self, failure=None, invalid_evidence=None):
        self.failure = failure
        self.invalid_evidence = invalid_evidence
        self.calls = []
        self.validated_evidence = None

    def prepare_target(self, plan):
        return self._record("prepare_target", plan)

    def install_stub_and_esp(self, plan):
        return self._record("install_stub_and_esp", plan)

    def prepare_recovery_handoff(self, plan):
        return self._record("prepare_recovery_handoff", plan)

    def validate_installed_checkpoint(
        self,
        plan,
        target_evidence,
        installed_evidence,
    ):
        self.calls.append("validate_installed_checkpoint")
        self.validated_evidence = (target_evidence, installed_evidence)

    def _record(self, name, plan):
        self.calls.append(name)
        if self.failure == name:
            raise RuntimeError("synthetic crash")
        if self.invalid_evidence == name:
            return b""
        return f"{name}|{plan.plan_digest}".encode("utf-8")


if __name__ == "__main__":
    unittest.main()
