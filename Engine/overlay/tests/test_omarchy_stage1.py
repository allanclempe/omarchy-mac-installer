# SPDX-License-Identifier: MIT
from pathlib import Path
from types import SimpleNamespace
import sys
import tempfile
import unittest
from unittest.mock import patch


sys.path.insert(
    0,
    str(Path(__file__).resolve().parents[1] / "src"),
)

from omarchy_contract import Journal, normalized_inventory  # noqa: E402
from omarchy_stage1 import (  # noqa: E402
    AmbiguousMutationState,
    LAST_INSTALL_BOOT_SESSION_FILE,
    PREVIOUS_INSTALL_BOOT_SESSION_FILE,
    Stage1Error,
    has_active_apfs_resize_process,
    has_rebooted_since_interrupted_attempt,
    is_stranded_apfs_preparation,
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

    def test_preflight_stage_runs_before_intent_on_fresh_and_retry(self):
        events = []

        class PreflightingAdapter(RecordingStage1Adapter):
            def preflight_stage(self, stage_name, plan):
                events.append((
                    f"preflight:{stage_name}",
                    self.journal.has_event("apfs_preparation_started"),
                    "apfs-target-prepared" in self.journal.checkpoints,
                ))

            def _record(self, name, plan):
                events.append((
                    name,
                    self.journal.has_event("apfs_preparation_started"),
                    "apfs-target-prepared" in self.journal.checkpoints,
                ))
                return super()._record(name, plan)

        adapter = PreflightingAdapter()
        adapter.journal = self.journal
        outcome = run_stage1(self.plan, self.journal, adapter)

        self.assertEqual(outcome, "awaiting_recovery")
        self.assertEqual(
            events[:2],
            [
                ("preflight:prepare_target", False, False),
                ("prepare_target", True, False),
            ],
        )
        self.assertEqual(
            [item[0] for item in events],
            [
                "preflight:prepare_target",
                "prepare_target",
                "preflight:install_stub_and_esp",
                "install_stub_and_esp",
                "preflight:prepare_recovery_handoff",
                "prepare_recovery_handoff",
            ],
        )

        # Now verify retry of stranded apfs_preparation_started STILL executes
        # preflight_stage("prepare_target", plan) before prepare_target.
        retry_path = Path(self.temporary.name) / "retry-order.jsonl"
        retry_journal, retry_plan, live = self._planned_resize_journal(retry_path)
        retry_journal.event("apfs_preparation_started")
        Path(str(retry_path) + ".disk-identity").write_text(
            "sha256:" + "a" * 64 + "\n",
            encoding="utf-8",
        )
        reloaded = Journal(str(retry_path))
        events.clear()
        retry_adapter = PreflightingAdapter()
        retry_adapter.journal = reloaded
        retry_adapter.disk_identity_digest = lambda _plan: "sha256:" + "a" * 64
        with patch(
            "omarchy_stage1._read_boot_session_uuid",
            return_value="22222222-2222-4222-8222-222222222222",
        ):
            outcome = run_stage1(
                retry_plan,
                reloaded,
                retry_adapter,
                live_inventory=live,
                allow_unchanged_apfs_retry=True,
                has_active_resize=lambda: False,
                has_rebooted=lambda _path: True,
            )
        self.assertEqual(outcome, "awaiting_recovery")
        self.assertEqual(
            events[:2],
            [
                ("preflight:prepare_target", True, False),
                ("prepare_target", True, False),
            ],
        )

    def test_slots_only_getattr_legacy_adapter_does_not_fail_preflight_discovery(self):
        class SlotsAdapter:
            __slots__ = ("calls",)

            def __init__(self):
                self.calls = []

            def __getattr__(self, name):
                def operation(plan):
                    self.calls.append(name)
                    return f"{name}|{plan.plan_digest}".encode("utf-8")

                return operation

        adapter = SlotsAdapter()
        outcome = run_stage1(self.plan, self.journal, adapter)
        self.assertEqual(outcome, "awaiting_recovery")
        self.assertEqual(
            adapter.calls,
            ["prepare_target", "install_stub_and_esp", "prepare_recovery_handoff"],
        )

        # A callable stored directly in a preflight_stage slot IS invoked.
        slot_calls = []

        class SlottedPreflightAdapter:
            __slots__ = ("preflight_stage", "calls")

            def __init__(self):
                self.calls = []
                self.preflight_stage = lambda stage, plan: slot_calls.append(stage)

            def prepare_target(self, plan):
                self.calls.append("prepare_target")
                return f"prepare_target|{plan.plan_digest}".encode("utf-8")

            def install_stub_and_esp(self, plan):
                self.calls.append("install_stub_and_esp")
                return f"install_stub_and_esp|{plan.plan_digest}".encode("utf-8")

            def prepare_recovery_handoff(self, plan):
                self.calls.append("prepare_recovery_handoff")
                return f"prepare_recovery_handoff|{plan.plan_digest}".encode("utf-8")

        slot_path = Path(self.temporary.name) / "slot-preflight.jsonl"
        slot_journal, slot_plan, _ = self._planned_free_journal(slot_path)
        slot_adapter = SlottedPreflightAdapter()
        with patch(
            "omarchy_stage1._read_boot_session_uuid",
            return_value="22222222-2222-4222-8222-222222222222",
        ):
            self.assertEqual(
                run_stage1(slot_plan, slot_journal, slot_adapter),
                "awaiting_recovery",
            )
        self.assertEqual(
            slot_calls,
            ["prepare_target", "install_stub_and_esp", "prepare_recovery_handoff"],
        )

        # Shadowing a class preflight_stage method with False must not crash.
        class ShadowedAdapter(RecordingStage1Adapter):
            def preflight_stage(self, stage_name, plan):
                raise AssertionError("shadowed method must not run")

        shadow_path = Path(self.temporary.name) / "shadowed-preflight.jsonl"
        shadow_journal, shadow_plan, _ = self._planned_free_journal(shadow_path)
        shadow_adapter = ShadowedAdapter()
        shadow_adapter.preflight_stage = False
        with patch(
            "omarchy_stage1._read_boot_session_uuid",
            return_value="22222222-2222-4222-8222-222222222222",
        ):
            self.assertEqual(
                run_stage1(shadow_plan, shadow_journal, shadow_adapter),
                "awaiting_recovery",
            )

    def test_boot_session_write_failure_aborts_before_prepare_target(self):
        retry_path = Path(self.temporary.name) / "marker-write-fail.jsonl"
        retry_journal, retry_plan, live = self._planned_resize_journal(retry_path)
        retry_journal.event("apfs_preparation_started")
        Path(str(retry_path) + ".disk-identity").write_text(
            "sha256:" + "a" * 64 + "\n",
            encoding="utf-8",
        )
        Path(str(retry_path) + ".boot-session").write_text(
            "11111111-1111-4111-8111-111111111111\n",
            encoding="utf-8",
        )
        reloaded = Journal(str(retry_path))
        adapter = RecordingStage1Adapter()
        adapter.disk_identity_digest = lambda _plan: "sha256:" + "a" * 64

        with patch(
            "omarchy_stage1._read_boot_session_uuid",
            side_effect=OSError("sysctl unavailable"),
        ):
            with self.assertRaisesRegex(
                Stage1Error,
                "could not record boot session before mutation",
            ):
                run_stage1(
                    retry_plan,
                    reloaded,
                    adapter,
                    live_inventory=live,
                    allow_unchanged_apfs_retry=True,
                    has_active_resize=lambda: False,
                    has_rebooted=lambda _path: True,
                )
        self.assertEqual(adapter.calls, [])

    def test_cross_reboot_disk_identity_sidecar_rejects_recreated_partition_and_missing_or_corrupt_sidecar(self):
        import os

        boot1 = "11111111-1111-4111-8111-111111111111"
        boot2 = "22222222-2222-4222-8222-222222222222"
        digest_boot1 = "sha256:" + "a" * 64
        digest_recreated = "sha256:" + "b" * 64

        class IdentityAdapter(RecordingStage1Adapter):
            def __init__(self, digest, failure=None):
                super().__init__(failure=failure)
                self._digest = digest

            def disk_identity_digest(self, plan):
                return self._digest

        # 1. Boot 1 crashes during prepare_target after durably recording .disk-identity.
        path = Path(self.temporary.name) / "disk-identity.jsonl"
        journal, plan, live = self._planned_resize_journal(path)
        boot1_adapter = IdentityAdapter(digest_boot1, failure="prepare_target")
        with patch("omarchy_stage1._read_boot_session_uuid", return_value=boot1):
            with self.assertRaisesRegex(RuntimeError, "synthetic crash"):
                run_stage1(plan, journal, boot1_adapter)
        sidecar = Path(str(path) + ".disk-identity")
        self.assertEqual(sidecar.read_text(encoding="utf-8").strip(), digest_boot1)

        # 2. Boot 2 with a recreated partition (new UUID -> different digest) fails closed before prepare_target.
        reloaded = Journal(str(path))
        recreated_adapter = IdentityAdapter(digest_recreated)
        with patch("omarchy_stage1._read_boot_session_uuid", return_value=boot2):
            with self.assertRaises(AmbiguousMutationState):
                run_stage1(
                    plan,
                    reloaded,
                    recreated_adapter,
                    live_inventory=live,
                    allow_unchanged_apfs_retry=True,
                    has_active_resize=lambda: False,
                    has_rebooted=lambda _p: True,
                )
        self.assertEqual(recreated_adapter.calls, [])

        # 3. Boot 2 with corrupt sidecar, symlink, FIFO, or missing sidecar fails closed.
        for mode in ("corrupt", "symlink", "fifo", "missing"):
            if sidecar.exists() or sidecar.is_symlink():
                sidecar.unlink()
            if mode == "corrupt":
                sidecar.write_text("not-a-digest\n", encoding="utf-8")
            elif mode == "symlink":
                target = Path(self.temporary.name) / "real-digest"
                target.write_text(digest_boot1 + "\n", encoding="utf-8")
                sidecar.symlink_to(target)
            elif mode == "fifo":
                os.mkfifo(sidecar)
            failing_adapter = IdentityAdapter(digest_boot1)
            with patch("omarchy_stage1._read_boot_session_uuid", return_value=boot2):
                with self.assertRaises(AmbiguousMutationState, msg=mode):
                    run_stage1(
                        plan,
                        Journal(str(path)),
                        failing_adapter,
                        live_inventory=live,
                        allow_unchanged_apfs_retry=True,
                        has_active_resize=lambda: False,
                        has_rebooted=lambda _p: True,
                    )
            self.assertEqual(failing_adapter.calls, [], mode)

        # 3b. An adapter WITHOUT disk_identity_digest fails closed on APFS retry.
        sidecar.write_text(digest_boot1 + "\n", encoding="utf-8")
        no_hook_adapter = RecordingStage1Adapter()
        with patch("omarchy_stage1._read_boot_session_uuid", return_value=boot2):
            with self.assertRaises(AmbiguousMutationState):
                run_stage1(
                    plan,
                    Journal(str(path)),
                    no_hook_adapter,
                    live_inventory=live,
                    allow_unchanged_apfs_retry=True,
                    has_active_resize=lambda: False,
                    has_rebooted=lambda _p: True,
                )
        self.assertEqual(no_hook_adapter.calls, [])

        # 4. Boot 2 with matching .disk-identity completes cleanly (exact 10 lines).
        sidecar.write_text(digest_boot1 + "\n", encoding="utf-8")
        ok_adapter = IdentityAdapter(digest_boot1)
        with patch("omarchy_stage1._read_boot_session_uuid", return_value=boot2):
            outcome = run_stage1(
                plan,
                Journal(str(path)),
                ok_adapter,
                live_inventory=live,
                allow_unchanged_apfs_retry=True,
                has_active_resize=lambda: False,
                has_rebooted=lambda _p: True,
            )
        self.assertEqual(outcome, "awaiting_recovery")
        self.assertEqual(
            ok_adapter.calls,
            ["prepare_target", "install_stub_and_esp", "prepare_recovery_handoff"],
        )
        self.assertEqual(len(path.read_bytes().splitlines()), 10)

    def test_retry_rechecks_active_resize_immediately_before_prepare_target(self):
        retry_path = Path(self.temporary.name) / "late-resize.jsonl"
        retry_journal, retry_plan, live = self._planned_resize_journal(retry_path)
        retry_journal.event("apfs_preparation_started")
        Path(str(retry_path) + ".disk-identity").write_text(
            "sha256:" + "a" * 64 + "\n",
            encoding="utf-8",
        )
        reloaded = Journal(str(retry_path))
        adapter = RecordingStage1Adapter()
        adapter.disk_identity_digest = lambda _plan: "sha256:" + "a" * 64
        checks = iter([False, True])

        with patch(
            "omarchy_stage1._read_boot_session_uuid",
            return_value="22222222-2222-4222-8222-222222222222",
        ):
            with self.assertRaises(AmbiguousMutationState):
                run_stage1(
                    retry_plan,
                    reloaded,
                    adapter,
                    live_inventory=live,
                    allow_unchanged_apfs_retry=True,
                    has_active_resize=lambda: next(checks),
                    has_rebooted=lambda _path: True,
                )
        self.assertEqual(adapter.calls, [])

    def test_preflight_stage_failure_leaves_zero_event_records(self):
        class FailingPreflightAdapter(RecordingStage1Adapter):
            def preflight_stage(self, stage_name, plan):
                if stage_name == "prepare_target":
                    raise RuntimeError("precheck failed")

        adapter = FailingPreflightAdapter()
        with self.assertRaisesRegex(RuntimeError, "precheck failed"):
            run_stage1(self.plan, self.journal, adapter)

        self.assertEqual(adapter.calls, [])
        reloaded = Journal(str(self.path))
        self.assertEqual(reloaded.events, set())
        self.assertEqual(reloaded.checkpoints, {})
        self.assertEqual(len(self.path.read_bytes().splitlines()), 3)

    def test_unchanged_disk_retry_completes_for_resize_and_free_with_exact_lines(self):
        for kind in ("resize", "free"):
            with self.subTest(kind=kind):
                # 1. Pause at recovery_handoff_started -> exact 8 lines (seq 1..8).
                paused_path = Path(self.temporary.name) / f"{kind}-paused.jsonl"
                if kind == "resize":
                    journal, plan, live = self._planned_resize_journal(paused_path)
                else:
                    journal, plan, live = self._planned_free_journal(paused_path)
                journal.event("apfs_preparation_started")
                Path(str(paused_path) + ".disk-identity").write_text(
                    "sha256:" + "a" * 64 + "\n",
                    encoding="utf-8",
                )
                self.assertTrue(is_stranded_apfs_preparation(journal))

                resumed = Journal(str(paused_path))
                pausing_adapter = RecordingStage1Adapter(
                    failure="prepare_recovery_handoff"
                )
                pausing_adapter.disk_identity_digest = lambda _plan: "sha256:" + "a" * 64
                with patch(
                    "omarchy_stage1._read_boot_session_uuid",
                    return_value="22222222-2222-4222-8222-222222222222",
                ):
                    with self.assertRaisesRegex(RuntimeError, "synthetic crash"):
                        run_stage1(
                            plan,
                            resumed,
                            pausing_adapter,
                            live_inventory=live,
                            allow_unchanged_apfs_retry=True,
                            has_active_resize=lambda: False,
                            has_rebooted=lambda _path: True,
                        )
                lines = paused_path.read_bytes().splitlines()
                self.assertEqual(len(lines), 8)
                self.assertEqual(
                    resumed.events,
                    {
                        "apfs_preparation_started",
                        "stub_and_esp_started",
                        "recovery_handoff_started",
                    },
                )
                self.assertEqual(
                    list(resumed.checkpoints),
                    ["apfs-target-prepared", "stub-and-esp-installed"],
                )

                # 2. Complete all 3 stages -> exact 10 lines (seq 1..10).
                complete_path = Path(self.temporary.name) / f"{kind}-complete.jsonl"
                if kind == "resize":
                    journal2, plan2, live2 = self._planned_resize_journal(complete_path)
                else:
                    journal2, plan2, live2 = self._planned_free_journal(complete_path)
                journal2.event("apfs_preparation_started")
                Path(str(complete_path) + ".disk-identity").write_text(
                    "sha256:" + "a" * 64 + "\n",
                    encoding="utf-8",
                )
                resumed2 = Journal(str(complete_path))
                adapter2 = RecordingStage1Adapter()
                adapter2.disk_identity_digest = lambda _plan: "sha256:" + "a" * 64
                with patch(
                    "omarchy_stage1._read_boot_session_uuid",
                    return_value="22222222-2222-4222-8222-222222222222",
                ):
                    outcome = run_stage1(
                        plan2,
                        resumed2,
                        adapter2,
                        live_inventory=live2,
                        allow_unchanged_apfs_retry=True,
                        has_active_resize=lambda: False,
                        has_rebooted=lambda _path: True,
                    )
                self.assertEqual(outcome, "awaiting_recovery")
                self.assertEqual(
                    adapter2.calls,
                    [
                        "prepare_target",
                        "install_stub_and_esp",
                        "prepare_recovery_handoff",
                    ],
                )
                self.assertEqual(len(complete_path.read_bytes().splitlines()), 10)

    def test_unchanged_disk_retry_fail_closed_matrix(self):
        def make_stranded(name, kind="resize"):
            path = Path(self.temporary.name) / f"{name}.jsonl"
            if kind == "resize":
                journal, plan, live = self._planned_resize_journal(path)
            else:
                journal, plan, live = self._planned_free_journal(path)
            journal.event("apfs_preparation_started")
            return journal, plan, live

        # Default allow_unchanged_apfs_retry=False fails closed.
        journal, plan, live = make_stranded("default-disabled")
        with self.assertRaises(AmbiguousMutationState):
            validate_stage1_resume(
                plan,
                journal,
                live_inventory=live,
                has_active_resize=lambda: False,
                has_rebooted=lambda _p: True,
            )

        # Extra partition changes layout_digest -> fail closed.
        journal, plan, live = make_stranded("extra-part")
        extra_live = normalized_inventory(
            "disk0",
            [
                *live["candidates"],
                {
                    "kind": "free",
                    "source_identifier": "disk0s4",
                    "offset_bytes": 600 * 1024**3,
                    "length_bytes": 100 * 1024**3,
                    "minimum_install_bytes": 40 * 1024**3,
                    "minimum_container_bytes": 0,
                },
            ],
        )
        with self.assertRaises(AmbiguousMutationState):
            validate_stage1_resume(
                plan,
                journal,
                live_inventory=extra_live,
                allow_unchanged_apfs_retry=True,
                has_active_resize=lambda: False,
                has_rebooted=lambda _p: True,
            )

        # Shrunk disk0s2 GPT size changes layout_digest -> fail closed.
        journal, plan, live = make_stranded("shrunk-gpt")
        shrunk_candidate = dict(live["candidates"][0])
        shrunk_candidate["length_bytes"] -= 80 * 1024**3
        shrunk_live = normalized_inventory("disk0", [shrunk_candidate])
        with self.assertRaises(AmbiguousMutationState):
            validate_stage1_resume(
                plan,
                journal,
                live_inventory=shrunk_live,
                allow_unchanged_apfs_retry=True,
                has_active_resize=lambda: False,
                has_rebooted=lambda _p: True,
            )

        # Different system_store_identifier -> fail closed.
        journal, plan, live = make_stranded("diff-store")
        other_store_live = normalized_inventory("disk1", live["candidates"])
        with self.assertRaises(AmbiguousMutationState):
            validate_stage1_resume(
                plan,
                journal,
                live_inventory=other_store_live,
                allow_unchanged_apfs_retry=True,
                has_active_resize=lambda: False,
                has_rebooted=lambda _p: True,
            )

        # Tightened live minimum_container_bytes -> fail closed.
        journal, plan, live = make_stranded("tight-bounds")
        tight_candidate = dict(live["candidates"][0])
        tight_candidate["minimum_container_bytes"] = (
            tight_candidate["length_bytes"] - 10 * 1024**3
        )
        tight_live = normalized_inventory("disk0", [tight_candidate])
        with self.assertRaises(AmbiguousMutationState):
            validate_stage1_resume(
                plan,
                journal,
                live_inventory=tight_live,
                allow_unchanged_apfs_retry=True,
                has_active_resize=lambda: False,
                has_rebooted=lambda _p: True,
            )

        # Active resize process or probe exception -> fail closed.
        journal, plan, live = make_stranded("active-resize")
        for checker in (
            lambda: True,
            lambda: (_ for _ in ()).throw(OSError("ps failed")),
        ):
            with self.assertRaises(AmbiguousMutationState):
                validate_stage1_resume(
                    plan,
                    journal,
                    live_inventory=live,
                    allow_unchanged_apfs_retry=True,
                    has_active_resize=checker,
                    has_rebooted=lambda _p: True,
                )

        # Same boot or reboot probe exception -> fail closed.
        journal, plan, live = make_stranded("same-boot")
        for checker in (
            lambda _p: False,
            lambda _p: (_ for _ in ()).throw(OSError("sysctl failed")),
        ):
            with self.assertRaises(AmbiguousMutationState):
                validate_stage1_resume(
                    plan,
                    journal,
                    live_inventory=live,
                    allow_unchanged_apfs_retry=True,
                    has_active_resize=lambda: False,
                    has_rebooted=checker,
                )

        # Journal contains stub_and_esp_started -> fail closed.
        journal, plan, live = make_stranded("stub-started")
        journal.event("stub_and_esp_started")
        with self.assertRaises(AmbiguousMutationState):
            validate_stage1_resume(
                plan,
                journal,
                live_inventory=live,
                allow_unchanged_apfs_retry=True,
                has_active_resize=lambda: False,
                has_rebooted=lambda _p: True,
            )

        # Journal contains recovery_handoff_started -> fail closed.
        journal, plan, live = make_stranded("recovery-started")
        journal.event("recovery_handoff_started")
        with self.assertRaises(AmbiguousMutationState):
            validate_stage1_resume(
                plan,
                journal,
                live_inventory=live,
                allow_unchanged_apfs_retry=True,
                has_active_resize=lambda: False,
                has_rebooted=lambda _p: True,
            )

        # Journal contains apfs-target-prepared checkpoint + stub_and_esp_started -> fail closed.
        journal, plan, live = make_stranded("has-checkpoint")
        journal.checkpoint("apfs-target-prepared", "apfs_preparation", b"target")
        journal.event("stub_and_esp_started")
        with self.assertRaises(AmbiguousMutationState):
            validate_stage1_resume(
                plan,
                journal,
                live_inventory=live,
                allow_unchanged_apfs_retry=True,
                has_active_resize=lambda: False,
                has_rebooted=lambda _p: True,
            )

        # Replace plan with existing_removal_started -> fail closed.
        replace_path = Path(self.temporary.name) / "replace-stranded.jsonl"
        replace_journal, replace_plan, replace_live = self._planned_replace_journal(
            replace_path
        )
        replace_journal.event("existing_removal_started")
        with self.assertRaises(AmbiguousMutationState):
            validate_stage1_resume(
                replace_plan,
                replace_journal,
                live_inventory=replace_live,
                allow_unchanged_apfs_retry=True,
                has_active_resize=lambda: False,
                has_rebooted=lambda _p: True,
            )

        # Missing/corrupted inventory payload -> fail closed.
        journal, plan, live = make_stranded("missing-inventory")
        journal.inventory_payload = None
        with self.assertRaises(AmbiguousMutationState):
            validate_stage1_resume(
                plan,
                journal,
                live_inventory=live,
                allow_unchanged_apfs_retry=True,
                has_active_resize=lambda: False,
                has_rebooted=lambda _p: True,
            )

        # Changed plan_digest -> Stage1Error.
        journal, plan, live = make_stranded("changed-plan")
        wrong_plan = SimpleNamespace(**{**plan.__dict__, "plan_digest": "0" * 64})
        with self.assertRaises(Stage1Error):
            validate_stage1_resume(
                wrong_plan,
                journal,
                live_inventory=live,
                allow_unchanged_apfs_retry=True,
                has_active_resize=lambda: False,
                has_rebooted=lambda _p: True,
            )

    def test_active_apfs_resize_process_detection_and_fail_closed(self):
        self.assertTrue(
            has_active_apfs_resize_process(
                run_ps=lambda: "diskutil apfs resizeContainer disk0s2 842663104512\n"
            )
        )
        self.assertTrue(
            has_active_apfs_resize_process(
                run_ps=lambda: "/usr/sbin/diskutil AP resizeContainer /dev/disk0s2 0\n"
            )
        )
        # Global quiet modifier before apfs/ap must still be detected.
        self.assertTrue(
            has_active_apfs_resize_process(
                run_ps=lambda: "diskutil quiet apfs resizeContainer disk0s2 800g\n"
            )
        )
        # "limits" as a later partition name after a real size operand is STILL mutating.
        self.assertTrue(
            has_active_apfs_resize_process(
                run_ps=lambda: "/usr/sbin/diskutil apfs resizeContainer disk0s2 500g JHFS+ limits 0\n"
            )
        )
        # Only "limits" as the size operand is read-only.
        self.assertFalse(
            has_active_apfs_resize_process(
                run_ps=lambda: (
                    "/usr/sbin/diskutil apfs resizeContainer disk0s2 limits -plist\n"
                    "/usr/sbin/diskutil quiet apfs resizeContainer disk0s2 limits -plist\n"
                    "grep resizeContainer\n"
                    "/bin/zsh -c diskutil apfs resizeContainer disk0s2 0\n"
                )
            )
        )
        # Empty successful ps output and ps errors both fail closed.
        self.assertTrue(has_active_apfs_resize_process(run_ps=lambda: ""))
        self.assertTrue(has_active_apfs_resize_process(run_ps=lambda: "   \n"))
        self.assertTrue(
            has_active_apfs_resize_process(
                run_ps=lambda: (_ for _ in ()).throw(OSError("ps unavailable"))
            )
        )

    def test_reboot_gate_markers_and_performance_mtime_fallback(self):
        import os

        boot1 = "11111111-1111-4111-8111-111111111111"
        boot2 = "22222222-2222-4222-8222-222222222222"

        work = Path(self.temporary.name) / "helper-work"
        journals = work / "execution-journals"
        journals.mkdir(parents=True)
        journal_file = journals / ("a" * 64 + ".jsonl")
        journal_file.write_text("{}\n", encoding="utf-8")
        perf_file = Path(str(journal_file) + ".performance.jsonl")
        perf_file.write_text("{}\n", encoding="utf-8")

        # 1. No markers: fallback uses kern.boottime > newest_mtime across ALL files.
        os.utime(journal_file, (1_700_000_000, 1_700_000_000))
        os.utime(perf_file, (1_700_000_100, 1_700_000_100))
        self.assertFalse(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: 1_700_000_050.0,
            )
        )
        self.assertFalse(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: 1_700_000_100.0,
            )
        )
        self.assertTrue(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: 1_700_000_200.0,
            )
        )

        # Unreadable or non-UUID sysctls fail closed.
        self.assertFalse(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: (_ for _ in ()).throw(OSError("sysctl")),
                read_boot_time=lambda: 1_700_000_200.0,
            )
        )
        self.assertFalse(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: "not-a-uuid",
                read_boot_time=lambda: 1_700_000_200.0,
            )
        )
        self.assertFalse(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: (_ for _ in ()).throw(OSError("sysctl")),
            )
        )

        # 2. last-install-boot-session (when previous-install-boot-session absent).
        # Helper-wide markers are NOT bound to a specific journal, so a different
        # UUID still requires kern.boottime > newest_mtime across execution-journals/.
        last_marker = work / LAST_INSTALL_BOOT_SESSION_FILE
        last_marker.write_text(boot2 + "\n", encoding="utf-8")
        self.assertFalse(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: 1_700_000_200.0,
            )
        )
        last_marker.write_text(boot1 + "\n", encoding="utf-8")
        # Stale helper-wide marker with fresh same-boot journal mtime fails closed!
        self.assertFalse(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: 1_600_000_000.0,
            )
        )
        # Prior-boot helper marker + journal mtime older than boottime passes.
        self.assertTrue(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: 1_700_000_200.0,
            )
        )
        # Truncated/malformed UUID marker fails closed (never compares unequal as reboot!).
        last_marker.write_text("11111111-truncated\n", encoding="utf-8")
        self.assertFalse(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: 1_700_000_200.0,
            )
        )

        # 3. previous-install-boot-session overrides rotated last-install-boot-session,
        # and STILL requires kern.boottime > newest_mtime when per-journal marker is absent.
        prev_marker = work / PREVIOUS_INSTALL_BOOT_SESSION_FILE
        last_marker.write_text(boot2 + "\n", encoding="utf-8")
        prev_marker.write_text(boot1 + "\n", encoding="utf-8")
        self.assertFalse(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: 1_600_000_000.0,
            )
        )
        self.assertTrue(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: 1_700_000_200.0,
            )
        )
        prev_marker.write_text(boot2 + "\n", encoding="utf-8")
        self.assertFalse(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: 1_700_000_200.0,
            )
        )
        prev_marker.write_text("absent\n", encoding="utf-8")
        self.assertTrue(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: 1_700_000_200.0,
            )
        )
        self.assertFalse(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: 1_700_000_050.0,
            )
        )
        prev_marker.write_text("corrupt-token\n", encoding="utf-8")
        self.assertFalse(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: 1_700_000_200.0,
            )
        )

        # 4. Per-journal .boot-session takes highest precedence and rejects symlinks/FIFOs/malformed UUIDs.
        per_journal = Path(str(journal_file) + ".boot-session")
        per_journal.write_text(boot2 + "\n", encoding="utf-8")
        self.assertFalse(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: 1_700_000_200.0,
            )
        )
        per_journal.write_text(boot1 + "\n", encoding="utf-8")
        self.assertTrue(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: 1_600_000_000.0,
            )
        )
        per_journal.write_text("truncated\n", encoding="utf-8")
        self.assertFalse(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: 1_700_000_200.0,
            )
        )
        per_journal.unlink()
        per_journal.symlink_to(last_marker)
        self.assertFalse(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: 1_700_000_200.0,
            )
        )
        per_journal.unlink()
        os.mkfifo(per_journal)
        self.assertFalse(
            has_rebooted_since_interrupted_attempt(
                str(journal_file),
                read_boot_session_uuid=lambda: boot2,
                read_boot_time=lambda: 1_700_000_200.0,
            )
        )

    def _planned_resize_journal(self, path):
        journal = Journal(str(path))
        journal.inspection("apple,j314s", "supported")
        candidate = {
            "kind": "resize",
            "source_identifier": "disk0s2",
            "offset_bytes": 1 * 1024**3,
            "length_bytes": 500 * 1024**3,
            "minimum_install_bytes": 64 * 1024**3,
            "minimum_container_bytes": 320 * 1024**3,
        }
        layout = journal.inventory("disk0", [candidate])
        digest = journal.plan(
            device_identifier="apple,j314s",
            layout_digest=layout,
            candidate_kind="resize",
            source_identifier="disk0s2",
            requested_length_bytes=80 * 1024**3,
            engine_version="v0.9.2-omarchy.test",
            engine_digest="sha256:" + "d" * 64,
            metadata_digest="sha256:" + "e" * 64,
            payload_digest="sha256:" + "f" * 64,
            required_human_steps=[
                "enterOneTrueRecovery",
                "authenticateMachineOwner",
            ],
        )
        plan = SimpleNamespace(
            plan_digest=digest,
            candidate_kind="resize",
            store_identifier="disk0",
            layout_digest=layout,
            source_identifier="disk0s2",
            offset_bytes=journal.plan_payload["offset_bytes"],
            length_bytes=journal.plan_payload["length_bytes"],
            minimum_container_bytes=320 * 1024**3,
        )
        return journal, plan, dict(journal.inventory_payload)

    def _planned_free_journal(self, path):
        journal = Journal(str(path))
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
        digest = journal.plan(
            device_identifier="apple,j314s",
            layout_digest=layout,
            candidate_kind="free",
            source_identifier="disk0s3",
            requested_length_bytes=80 * 1024**3,
            engine_version="v0.9.2-omarchy.test",
            engine_digest="sha256:" + "d" * 64,
            metadata_digest="sha256:" + "e" * 64,
            payload_digest="sha256:" + "f" * 64,
            required_human_steps=[
                "enterOneTrueRecovery",
                "authenticateMachineOwner",
            ],
        )
        plan = SimpleNamespace(
            plan_digest=digest,
            candidate_kind="free",
            store_identifier="disk0",
            layout_digest=layout,
            source_identifier="disk0s3",
            offset_bytes=journal.plan_payload["offset_bytes"],
            length_bytes=journal.plan_payload["length_bytes"],
            minimum_container_bytes=0,
        )
        return journal, plan, dict(journal.inventory_payload)

    def _planned_replace_journal(self, path):
        journal = Journal(str(path))
        journal.inspection("apple,j314s", "supported")
        candidate = {
            "kind": "replace",
            "source_identifier": "disk0s3",
            "offset_bytes": 500 * 1024**3,
            "length_bytes": 120 * 1024**3,
            "minimum_install_bytes": 64 * 1024**3,
            "minimum_container_bytes": 0,
            "identity_digest": "sha256:" + "9" * 64,
        }
        layout = journal.inventory("disk0", [candidate])
        digest = journal.plan(
            device_identifier="apple,j314s",
            layout_digest=layout,
            candidate_kind="replace",
            source_identifier="disk0s3",
            requested_length_bytes=120 * 1024**3,
            engine_version="v0.9.2-omarchy.test",
            engine_digest="sha256:" + "d" * 64,
            metadata_digest="sha256:" + "e" * 64,
            payload_digest="sha256:" + "f" * 64,
            required_human_steps=[
                "enterOneTrueRecovery",
                "authenticateMachineOwner",
            ],
        )
        plan = SimpleNamespace(
            plan_digest=digest,
            candidate_kind="replace",
            store_identifier="disk0",
            layout_digest=layout,
            source_identifier="disk0s3",
            offset_bytes=journal.plan_payload["offset_bytes"],
            length_bytes=journal.plan_payload["length_bytes"],
            minimum_container_bytes=0,
        )
        return journal, plan, dict(journal.inventory_payload)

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
