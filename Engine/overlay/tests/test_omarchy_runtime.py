# SPDX-License-Identifier: MIT
import json
import os
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch
import sys
import tempfile
import unittest


sys.modules.setdefault(
    "asahi_firmware",
    SimpleNamespace(core=SimpleNamespace(FWPackage=object)),
)
sys.modules.setdefault("osinstall", SimpleNamespace(OSInstaller=object))
sys.modules.setdefault("stub", SimpleNamespace(StubInstaller=object))
sys.modules.setdefault(
    "util",
    SimpleNamespace(align_down=lambda value, alignment: value),
)

from omarchy_contract import Journal
from omarchy_execution import ExecutionAdmissionError
from omarchy_planner import PlanningError
from omarchy_runtime import EngineRuntime, EngineRuntimeError
from omarchy_stage1 import AmbiguousMutationState


class EngineRuntimeTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.journal_path = self.root / "engine.jsonl"
        self.inventory = {
            "system_store_identifier": "disk0",
            "candidates": [
                {
                    "kind": "free",
                    "source_identifier": "disk0s3",
                    "offset_bytes": 400_000_000_000,
                    "length_bytes": 100_000_000_000,
                    "minimum_install_bytes": 40_000_000_000,
                    "minimum_container_bytes": 0,
                }
            ],
        }
        self.plan = self._build_plan(self.inventory)
        # Installs verify the app's decoder first; its own tests cover how.
        decoder = patch("omarchy_runtime.omarchy_apple_aea.decoder")
        self.decoder = decoder.start()
        self.addCleanup(decoder.stop)

    def tearDown(self):
        self.temporary.cleanup()

    def test_no_engine_environment_returns_none(self):
        self.assertIsNone(EngineRuntime.from_environment({}))

        with self.assertRaisesRegex(
            EngineRuntimeError,
            "engine mode is missing",
        ):
            EngineRuntime.from_environment(
                {"OMARCHY_ENGINE_JOURNAL": str(self.journal_path)}
            )

    def test_install_requires_the_complete_helper_environment(self):
        with self.assertRaisesRegex(
            EngineRuntimeError,
            "OMARCHY_ENGINE_BINDING_DIGEST",
        ):
            EngineRuntime.from_environment(
                {
                    "OMARCHY_ENGINE_MODE": "install",
                    "OMARCHY_ENGINE_JOURNAL": str(self.journal_path),
                }
            )

    def test_install_requires_the_apps_verified_decoder_before_any_change(self):
        import omarchy_apple_aea
        for mode in ("install", "retry-recovery-authorization"):
            for key in (omarchy_apple_aea.DECODER_ENVIRONMENT, omarchy_apple_aea.REQUIREMENT_ENVIRONMENT):
                environment = self._install_environment()
                environment["OMARCHY_ENGINE_MODE"] = mode
                del environment[key]
                with self.subTest(mode=mode, key=key), self.assertRaisesRegex(EngineRuntimeError, key):
                    EngineRuntime.from_environment(environment)
            environment = self._install_environment()
            environment["OMARCHY_ENGINE_MODE"] = mode
            self.decoder.reset_mock()
            self.decoder.side_effect = omarchy_apple_aea.AppleInputError("not the installer app's signed decoder")
            with self.subTest(mode=mode), self.assertRaisesRegex(EngineRuntimeError, "signed decoder"):
                EngineRuntime.from_environment(environment)
            self.decoder.assert_called_once()
            checked = self.decoder.call_args.args[0]
            self.assertEqual(checked[omarchy_apple_aea.DECODER_ENVIRONMENT], "/var/db/test/omarchy-restore-image")
            self.decoder.side_effect = None
        self.decoder.reset_mock()
        for mode, environment in (("inspect", {"OMARCHY_ENGINE_JOURNAL": str(self.journal_path)}),
                                  ("plan", {"OMARCHY_ENGINE_JOURNAL": str(self.journal_path),
                                            "OMARCHY_ENGINE_REQUEST": "request.json",
                                            "OMARCHY_ENGINE_IDENTITY": "identity.json"})):
            with self.subTest(mode=mode):
                runtime = EngineRuntime.from_environment({"OMARCHY_ENGINE_MODE": mode, **environment})
                self.assertEqual(runtime.mode, mode)
        self.decoder.assert_not_called()

    def test_a_released_app_without_the_installer_name_still_runs(self):
        # Apps released before OMARCHY_INSTALLER_NAME must keep working with
        # a newer engine; the Recovery setup then takes its title from DISTRO.
        for mode in ("install", "retry-recovery-authorization"):
            environment = self._install_environment()
            environment["OMARCHY_ENGINE_MODE"] = mode
            del environment["OMARCHY_INSTALLER_NAME"]
            with self.subTest(mode=mode):
                runtime = EngineRuntime.from_environment(environment)
                self.assertEqual(runtime.mode, mode)

    def test_released_apps_without_helper_template_use_the_image_contract(self):
        environment = self._install_environment()
        for key in ("OMARCHY_RECOVERY_APP", "OMARCHY_RECOVERY_MANIFEST",
                    "OMARCHY_RECOVERY_REQUIREMENT"):
            del environment[key]
        runtime = EngineRuntime.from_environment(environment)
        runtime.inspect("j314sap", True)
        adapter = Mock()
        with patch("omarchy_runtime.omarchy_planner.collect_inventory", return_value=self.inventory), \
             patch("omarchy_runtime.omarchy_execution.admit_execution", return_value=self.plan), \
             patch("omarchy_runtime.omarchy_asahi.AsahiStage1Adapter", return_value=adapter) as create, \
             patch("omarchy_runtime.omarchy_stage1.run_stage1", return_value="awaiting_recovery"):
            self.assertEqual(self._run_layout(runtime), "awaiting_recovery")
        self.assertIsNone(create.call_args.kwargs["recovery_app"])
        self.assertIsNone(create.call_args.kwargs["recovery_manifest"])
        self.assertIsNone(create.call_args.kwargs["recovery_requirement"])

    def test_install_requires_owner_and_recovery_branding(self):
        for key in (
            "OMARCHY_MACHINE_OWNER",
            "DISTRO",
            "DISTRO_DOCS",
        ):
            environment = self._install_environment()
            del environment[key]
            with self.subTest(key=key), self.assertRaisesRegex(
                EngineRuntimeError,
                key,
            ):
                EngineRuntime.from_environment(environment)

    def test_fresh_install_records_admitted_plan_then_runs_adapter(self):
        runtime = EngineRuntime.from_environment(self._install_environment())
        runtime.inspect("j314sap", True)
        adapter = Mock()
        adapter.preflight = Mock()

        with patch(
            "omarchy_runtime.omarchy_planner.collect_inventory",
            return_value=self.inventory,
        ), patch(
            "omarchy_runtime.omarchy_execution.admit_execution",
            return_value=self.plan,
        ), patch(
            "omarchy_runtime.omarchy_asahi.AsahiStage1Adapter",
            return_value=adapter,
        ), patch(
            "omarchy_runtime.omarchy_stage1.run_stage1",
            return_value="awaiting_recovery",
        ) as run_stage1:
            outcome = self._run_layout(runtime)

        self.assertEqual(outcome, "awaiting_recovery")
        self.assertEqual(runtime.journal.plan_digest, self.plan.plan_digest)
        adapter.preflight.assert_called_once_with(self.plan)
        run_stage1.assert_called_once_with(
            self.plan,
            runtime.journal,
            adapter,
        )

    def test_pre_mutation_resume_admits_against_fresh_safety_bounds(self):
        self._seed_plan(self.journal_path, self.inventory, self.plan)
        self._write_execution_inputs()
        runtime = EngineRuntime.from_environment(self._install_environment())
        runtime.inspect("j314sap", True)
        changed = self._copy_inventory()
        changed["candidates"][0]["minimum_install_bytes"] += 1_000_000
        adapter = Mock()
        adapter.preflight = Mock()

        with patch(
            "omarchy_runtime.omarchy_planner.collect_inventory",
            return_value=changed,
        ), patch(
            "omarchy_runtime.omarchy_asahi.AsahiStage1Adapter",
            return_value=adapter,
        ), patch(
            "omarchy_runtime.omarchy_stage1.run_stage1",
            return_value="awaiting_recovery",
        ):
            self._run_layout(runtime)

        self.assertEqual(
            adapter.preflight.call_args.args[0].minimum_install_bytes,
            40_001_000_000,
        )
        adapter.preflight.assert_called_once()

    def test_pre_mutation_resume_rejects_newly_unsafe_bounds(self):
        self._seed_plan(self.journal_path, self.inventory, self.plan)
        self._write_execution_inputs()
        runtime = EngineRuntime.from_environment(self._install_environment())
        runtime.inspect("j314sap", True)
        changed = self._copy_inventory()
        changed["candidates"][0]["minimum_install_bytes"] = 81_000_000_000

        with patch(
            "omarchy_runtime.omarchy_planner.collect_inventory",
            return_value=changed,
        ), patch(
            "omarchy_runtime.omarchy_asahi.AsahiStage1Adapter",
        ) as adapter_type:
            with self.assertRaisesRegex(
                ExecutionAdmissionError,
                "approved extent is too small",
            ):
                self._run_layout(runtime)

        adapter_type.assert_not_called()

    def test_ambiguous_resume_stops_before_adapter_preflight(self):
        journal = self._seed_plan(
            self.journal_path,
            self.inventory,
            self.plan,
        )
        journal.event("apfs_preparation_started")
        runtime = EngineRuntime.from_environment(self._install_environment())
        runtime.inspect("j314sap", True)

        with patch(
            "omarchy_runtime.omarchy_planner.collect_inventory",
            return_value=self.inventory,
        ), patch(
            "omarchy_runtime.omarchy_execution.admit_execution",
            return_value=self.plan,
        ), patch(
            "omarchy_runtime.omarchy_asahi.AsahiStage1Adapter",
        ) as adapter_type:
            with self.assertRaisesRegex(
                Exception,
                "has no completion checkpoint",
            ):
                self._run_layout(runtime)

        adapter_type.assert_not_called()

    def test_completed_resume_skips_adapter_and_mutations(self):
        journal = self._seed_plan(
            self.journal_path,
            self.inventory,
            self.plan,
        )
        for event, identifier, phase in (
            (
                "apfs_preparation_started",
                "apfs-target-prepared",
                "apfs_preparation",
            ),
            (
                "stub_and_esp_started",
                "stub-and-esp-installed",
                "stub_and_esp",
            ),
            (
                "recovery_handoff_started",
                "recovery-handoff-prepared",
                "awaiting_recovery",
            ),
        ):
            journal.event(event)
            journal.checkpoint(identifier, phase, identifier.encode())
        journal.completion("awaiting_recovery")
        runtime = EngineRuntime.from_environment(self._install_environment())
        runtime.inspect("j314sap", True)

        with patch(
            "omarchy_runtime.omarchy_planner.collect_inventory",
            return_value={
                "system_store_identifier": "disk0",
                "candidates": [],
            },
        ), patch(
            "omarchy_runtime.omarchy_execution.admit_execution",
            return_value=self.plan,
        ), patch(
            "omarchy_runtime.omarchy_asahi.AsahiStage1Adapter",
        ) as adapter_type, patch(
            "omarchy_runtime.omarchy_stage1.run_stage1",
        ) as run_stage1:
            outcome = self._run_layout(runtime)

        self.assertEqual(outcome, "awaiting_recovery")
        adapter_type.assert_not_called()
        run_stage1.assert_not_called()

    def test_recovery_retry_uses_strict_bless_only_path(self):
        journal = self._seed_plan(
            self.journal_path,
            self.inventory,
            self.plan,
        )
        journal.event("apfs_preparation_started")
        journal.checkpoint(
            "apfs-target-prepared",
            "apfs_preparation",
            b"target",
        )
        journal.event("stub_and_esp_started")
        journal.checkpoint(
            "stub-and-esp-installed",
            "stub_and_esp",
            b"installed",
        )
        journal.event("recovery_handoff_started")
        environment = self._install_environment()
        environment["OMARCHY_ENGINE_MODE"] = (
            "retry-recovery-authorization"
        )
        runtime = EngineRuntime.from_environment(environment)
        runtime.inspect("j314sap", True)
        adapter = Mock()
        adapter.preflight = Mock()

        with patch(
            "omarchy_runtime.omarchy_planner.collect_inventory",
            return_value={
                "system_store_identifier": "disk0",
                "candidates": [],
            },
        ), patch(
            "omarchy_runtime.omarchy_execution.admit_execution",
            return_value=self.plan,
        ), patch(
            "omarchy_runtime.omarchy_asahi.AsahiStage1Adapter",
            return_value=adapter,
        ), patch(
            "omarchy_runtime.omarchy_stage1.retry_recovery_authorization",
            return_value="awaiting_recovery",
        ) as retry, patch(
            "omarchy_runtime.omarchy_stage1.run_stage1",
        ) as run_stage1:
            outcome = self._run_layout(runtime)

        self.assertEqual(outcome, "awaiting_recovery")
        adapter.preflight.assert_called_once_with(self.plan)
        retry.assert_called_once_with(
            self.plan,
            runtime.journal,
            adapter,
        )
        run_stage1.assert_not_called()

    def test_stranded_apfs_retry_succeeds_after_reboot_even_with_preflight_perf_log(self):
        # End-to-end positive retry across resize and free plans, proving that
        # timing("preflight") writing .performance.jsonl does not falsely trip
        # the reboot check when run_stage1 re-validates resume state.
        for kind in ("resize", "free"):
            with self.subTest(kind=kind):
                work = self.root / f"work-{kind}"
                journals = work / "execution-journals"
                journals.mkdir(parents=True)
                journal_path = journals / ("a" * 64 + ".jsonl")
                perf_path = Path(str(journal_path) + ".performance.jsonl")
                if kind == "resize":
                    inventory = {
                        "system_store_identifier": "disk0",
                        "candidates": [
                            {
                                "kind": "resize",
                                "source_identifier": "disk0s2",
                                "offset_bytes": 1_073_741_824,
                                "length_bytes": 500_000_000_000,
                                "minimum_install_bytes": 40_000_000_000,
                                "minimum_container_bytes": 320_000_000_000,
                            }
                        ],
                    }
                    plan = self._build_resize_plan(inventory)
                else:
                    inventory = self.inventory
                    plan = self.plan

                journal = self._seed_plan(journal_path, inventory, plan)
                journal.event("apfs_preparation_started")
                disk_identity_path = Path(str(journal_path) + ".disk-identity")
                disk_identity_path.write_text(
                    "sha256:" + "a" * 64 + "\n",
                    encoding="utf-8",
                )
                # Mark the stranded journal and sidecar as older than kern.boottime (no boot-session marker).
                os.utime(journal_path, (1_700_000_000, 1_700_000_000))
                os.utime(disk_identity_path, (1_700_000_000, 1_700_000_000))
                self._write_execution_inputs(plan)

                environment = self._install_environment()
                environment["OMARCHY_ENGINE_JOURNAL"] = str(journal_path)
                environment["OMARCHY_ENGINE_PLAN_DIGEST"] = plan.plan_digest
                runtime = EngineRuntime.from_environment(environment)
                runtime.inspect("j314sap", True)

                class CompletingAdapter:
                    def __init__(self):
                        self.calls = []

                    def preflight(self, admitted):
                        self.calls.append("preflight")

                    def preflight_stage(self, stage_name, admitted):
                        self.calls.append(f"preflight_stage:{stage_name}")

                    def disk_identity_digest(self, admitted):
                        return "sha256:" + "a" * 64

                    def prepare_target(self, admitted):
                        self.calls.append("prepare_target")
                        return b"target"

                    def install_stub_and_esp(self, admitted):
                        self.calls.append("install_stub_and_esp")
                        return b"installed"

                    def prepare_recovery_handoff(self, admitted):
                        self.calls.append("prepare_recovery_handoff")
                        return b"recovery"

                adapter = CompletingAdapter()
                with patch.dict(
                    os.environ,
                    {"OMARCHY_PERFORMANCE_LOG": str(perf_path)},
                ), patch(
                    "omarchy_runtime.omarchy_planner.collect_inventory",
                    return_value=inventory,
                ), patch(
                    "omarchy_runtime.omarchy_asahi.AsahiStage1Adapter",
                    return_value=adapter,
                ), patch(
                    "omarchy_stage1.has_active_apfs_resize_process",
                    return_value=False,
                ), patch(
                    "omarchy_stage1._read_boot_session_uuid",
                    return_value="22222222-2222-4222-8222-222222222222",
                ), patch(
                    "omarchy_stage1._read_boot_time",
                    return_value=1_700_000_500.0,
                ):
                    outcome = self._run_layout(runtime)

                self.assertEqual(outcome, "awaiting_recovery")
                self.assertTrue(perf_path.exists())
                self.assertEqual(
                    adapter.calls,
                    [
                        "preflight",
                        "preflight_stage:prepare_target",
                        "prepare_target",
                        "preflight_stage:install_stub_and_esp",
                        "install_stub_and_esp",
                        "preflight_stage:prepare_recovery_handoff",
                        "prepare_recovery_handoff",
                    ],
                )
                self.assertEqual(len(journal_path.read_bytes().splitlines()), 10)

    def test_stranded_apfs_retry_fails_closed_when_disk_or_mode_or_host_unsafe(self):
        # 1. Extra partition (layout_digest changed) -> AmbiguousMutationState.
        journal = self._seed_plan(self.journal_path, self.inventory, self.plan)
        journal.event("apfs_preparation_started")
        self._write_execution_inputs()
        extra = self._copy_inventory()
        extra["candidates"].append(
            {
                "kind": "free",
                "source_identifier": "disk0s4",
                "offset_bytes": 600_000_000_000,
                "length_bytes": 50_000_000_000,
                "minimum_install_bytes": 40_000_000_000,
                "minimum_container_bytes": 0,
            }
        )
        runtime = EngineRuntime.from_environment(self._install_environment())
        runtime.inspect("j314sap", True)
        with patch(
            "omarchy_runtime.omarchy_planner.collect_inventory",
            return_value=extra,
        ), patch(
            "omarchy_runtime.omarchy_asahi.AsahiStage1Adapter",
        ) as adapter_type, patch(
            "omarchy_stage1.has_active_apfs_resize_process",
            return_value=False,
        ), patch(
            "omarchy_stage1.has_rebooted_since_interrupted_attempt",
            return_value=True,
        ):
            with self.assertRaises(AmbiguousMutationState):
                self._run_layout(runtime)
        adapter_type.assert_not_called()

        # 2. retry-recovery-authorization on stranded apfs_preparation_started -> fails closed.
        env_retry = self._install_environment()
        env_retry["OMARCHY_ENGINE_MODE"] = "retry-recovery-authorization"
        runtime_retry = EngineRuntime.from_environment(env_retry)
        runtime_retry.inspect("j314sap", True)
        with patch(
            "omarchy_runtime.omarchy_planner.collect_inventory",
            return_value=self.inventory,
        ), patch(
            "omarchy_runtime.omarchy_asahi.AsahiStage1Adapter",
        ) as adapter_type, patch(
            "omarchy_stage1.has_active_apfs_resize_process",
            return_value=False,
        ), patch(
            "omarchy_stage1.has_rebooted_since_interrupted_attempt",
            return_value=True,
        ):
            with self.assertRaises(AmbiguousMutationState):
                self._run_layout(runtime_retry)
        adapter_type.assert_not_called()

        # 3. Active resize -> AmbiguousMutationState.
        runtime_active = EngineRuntime.from_environment(self._install_environment())
        runtime_active.inspect("j314sap", True)
        with patch(
            "omarchy_runtime.omarchy_planner.collect_inventory",
            return_value=self.inventory,
        ), patch(
            "omarchy_runtime.omarchy_asahi.AsahiStage1Adapter",
        ) as adapter_type, patch(
            "omarchy_stage1.has_active_apfs_resize_process",
            return_value=True,
        ), patch(
            "omarchy_stage1.has_rebooted_since_interrupted_attempt",
            return_value=True,
        ):
            with self.assertRaises(AmbiguousMutationState):
                self._run_layout(runtime_active)
        adapter_type.assert_not_called()

        # 4. Tightened live minimum bounds -> ExecutionAdmissionError before adapter.
        tight = self._copy_inventory()
        tight["candidates"][0]["minimum_install_bytes"] = 85_000_000_000
        runtime_tight = EngineRuntime.from_environment(self._install_environment())
        runtime_tight.inspect("j314sap", True)
        with patch(
            "omarchy_runtime.omarchy_planner.collect_inventory",
            return_value=tight,
        ), patch(
            "omarchy_runtime.omarchy_asahi.AsahiStage1Adapter",
        ) as adapter_type, patch(
            "omarchy_stage1.has_active_apfs_resize_process",
            return_value=False,
        ), patch(
            "omarchy_stage1.has_rebooted_since_interrupted_attempt",
            return_value=True,
        ):
            with self.assertRaises(ExecutionAdmissionError):
                self._run_layout(runtime_tight)
        adapter_type.assert_not_called()

        # 5. Live trapped space (CapacityCeiling < part.size) fails in collect_inventory
        # with PlanningError and never reaches retry admission.
        runtime_trapped = EngineRuntime.from_environment(self._install_environment())
        runtime_trapped.inspect("j314sap", True)
        macos_part = SimpleNamespace(
            name="disk0s2",
            offset=1_073_741_824,
            size=500_000_000_000,
            free=False,
            type="Apple_APFS",
            container={"CapacityCeiling": 420_000_000_000, "CapacityFree": 100_000_000_000},
            os=[SimpleNamespace(version="26.6.2", stub=False)],
            uuid="UUID-MACOS",
            label=None,
            info={},
        )
        trapped_installer = SimpleNamespace(
            parts=[macos_part],
            cur_disk="disk0",
            sys_disk="disk0",
            data={
                "os_list": [
                    {
                        "omarchy_target": "apple-silicon-full-os",
                        "default_os_name": "Omarchy",
                        "minimum_size": 40_000_000_000,
                    }
                ]
            },
            dutil=SimpleNamespace(
                disks={"disk0": {"Content": "GUID_partition_scheme"}},
                get_disk_size=lambda _disk: 1_000_000_000_000,
            ),
            get_resize_bounds=lambda _part: {
                "total_bytes": 420_000_000_000,
                "free_bytes": 100_000_000_000,
                "diskutil_minimum_bytes": 320_000_000_000,
            },
        )
        fake_osinstall = SimpleNamespace(
            OSInstaller=lambda _dutil, _data, _template: SimpleNamespace(
                min_recommended_size=40_000_000_000,
                min_size=40_000_000_000,
            )
        )
        with patch("omarchy_planner.osinstall", fake_osinstall), patch(
            "omarchy_runtime.omarchy_asahi.AsahiStage1Adapter",
        ) as adapter_type:
            with self.assertRaisesRegex(
                PlanningError, "inconsistent macOS resize metrics"
            ):
                runtime_trapped.run_layout(
                    installer=trapped_installer,
                    free_parts=[],
                    resizable_parts=[macos_part],
                    stub_size=2_500_000_000,
                    part_align=1_048_576,
                )
        adapter_type.assert_not_called()

    def test_explicit_repair_uses_only_repair_inventory_and_dispatch(self):
        repair_inventory = {
            "system_store_identifier": "disk0",
            "candidates": [
                {
                    "kind": "repair",
                    "source_identifier": "disk0s2",
                    "offset_bytes": 857_747_943_424,
                    "length_bytes": 137_438_953_472,
                    "minimum_install_bytes": 137_438_953_472,
                    "minimum_container_bytes": 0,
                    "identity_digest": "sha256:" + "9" * 64,
                }
            ],
        }
        plan = self._build_repair_plan(repair_inventory)
        environment = self._install_environment()
        environment["OMARCHY_ENGINE_REPAIR_MANIFEST"] = str(
            self.root / "repair.json"
        )
        environment["OMARCHY_ENGINE_PLAN_DIGEST"] = plan.plan_digest
        runtime = EngineRuntime.from_environment(environment)
        runtime.inspect("j314sap", True)
        adapter = Mock()
        installer = object()

        with patch(
            "omarchy_runtime.omarchy_repair.load_repair_manifest",
            return_value={
                "operation": "repair-installed-system",
                "device_identifier": "apple,j314s",
            },
        ), patch(
            "omarchy_runtime.omarchy_repair.collect_repair_inventory",
            return_value=repair_inventory,
        ) as collect_repair, patch(
            "omarchy_runtime.omarchy_execution.admit_execution",
            return_value=plan,
        ), patch(
            "omarchy_runtime.omarchy_asahi.AsahiInPlaceRepairAdapter",
            return_value=adapter,
        ), patch(
            "omarchy_runtime.omarchy_repair.run_repair",
            return_value="installed",
        ) as run_repair, patch(
            "omarchy_runtime.omarchy_planner.collect_inventory",
        ) as collect_install, patch(
            "omarchy_runtime.omarchy_stage1.run_stage1",
        ) as run_stage1:
            outcome = runtime.run_layout(
                installer=installer,
                free_parts=[],
                resizable_parts=[],
                stub_size=2_500_000_000,
                part_align=1_048_576,
            )

        self.assertEqual(outcome, "installed")
        collect_repair.assert_called_once()
        collect_install.assert_not_called()
        run_repair.assert_called_once_with(plan, runtime.journal, adapter)
        run_stage1.assert_not_called()

    def test_inspect_keeps_tight_containers_filtered_out_by_upstream(self):
        runtime = EngineRuntime.from_environment({
            "OMARCHY_ENGINE_MODE": "inspect",
            "OMARCHY_ENGINE_JOURNAL": str(self.journal_path),
        })
        runtime.journal.inspection("apple,j314s", "supported")
        macos = [SimpleNamespace(version="15.7", stub=False)]
        tight = SimpleNamespace(type="Apple_APFS", container={"CapacityFree": 1}, os=macos)
        roomy = SimpleNamespace(type="Apple_APFS", container={}, os=macos)
        data = SimpleNamespace(name="data", type="Apple_APFS", container={}, os=[])
        # Like upstream's OSInfo, a real stub reports its macOS version.
        stub = SimpleNamespace(type="Apple_APFS", container={}, os=[SimpleNamespace(version="15.7", stub=True)])
        upstream_data = SimpleNamespace(name="upstream-data", type="Apple_APFS", container={}, os=[])
        recovery = SimpleNamespace(type="Apple_APFS_Recovery", container={}, os=macos)
        unknown = SimpleNamespace(type="Apple_APFS", container=None, os=macos)
        parts = [tight, roomy, data, stub, upstream_data, recovery, unknown]
        with patch("omarchy_runtime.omarchy_planner.collect_inventory", return_value=self.inventory) as collect:
            runtime.run_layout(installer=self._layout_installer(parts),
                               free_parts=[], resizable_parts=[roomy, upstream_data], stub_size=2_500_000_000,
                               part_align=1_048_576)
        self.assertEqual(collect.call_args.args[2], [tight, roomy, upstream_data])

    def test_an_m4_or_j614s_inspected_as_unsupported_gets_no_layout(self):
        for device_class in ("apple,j614s", "apple,j604"):
            with self.subTest(device_class=device_class):
                runtime = EngineRuntime.from_environment({
                    "OMARCHY_ENGINE_MODE": "inspect",
                    "OMARCHY_ENGINE_JOURNAL": str(self.journal_path.with_name(device_class)),
                })
                runtime.journal.inspection(device_class, "unsupported")
                with patch("omarchy_runtime.omarchy_planner.collect_inventory") as collect, \
                        self.assertRaisesRegex(EngineRuntimeError, "unsupported device has no layout"):
                    runtime.run_layout(installer=self._layout_installer([]), free_parts=[],
                                       resizable_parts=[], stub_size=2_500_000_000,
                                       part_align=1_048_576)
                collect.assert_not_called()

    def test_non_gpt_disk_does_not_offer_resize_candidates(self):
        runtime = EngineRuntime.from_environment({
            "OMARCHY_ENGINE_MODE": "inspect",
            "OMARCHY_ENGINE_JOURNAL": str(self.journal_path),
        })
        runtime.journal.inspection("apple,j314s", "supported")
        installer = self._layout_installer([SimpleNamespace(type="Apple_APFS", container={})])
        installer.dutil.disks["disk0"]["Content"] = "FDisk_partition_scheme"
        with patch("omarchy_runtime.omarchy_planner.collect_inventory", return_value=self.inventory) as collect:
            runtime.run_layout(installer=installer, free_parts=[], resizable_parts=[],
                               stub_size=2_500_000_000, part_align=1_048_576)
        self.assertEqual(collect.call_args.args[2], [])

    @staticmethod
    def _layout_installer(parts):
        return SimpleNamespace(parts=parts, cur_disk="disk0", dutil=SimpleNamespace(
            disks={"disk0": {"Content": "GUID_partition_scheme"}}))

    def _install_environment(self):
        return {
            "OMARCHY_ENGINE_MODE": "install",
            "OMARCHY_ENGINE_JOURNAL": str(self.journal_path),
            "OMARCHY_ENGINE_REQUEST": str(self.root / "request.json"),
            "OMARCHY_ENGINE_IDENTITY": str(self.root / "identity.json"),
            "OMARCHY_ENGINE_METADATA": str(self.root / "metadata.json"),
            "OMARCHY_ENGINE_PAYLOAD": str(self.root / "payload.zip"),
            "OMARCHY_ENGINE_BINDING_DIGEST": "sha256:" + "b" * 64,
            "OMARCHY_ENGINE_PLAN_DIGEST": self.plan.plan_digest,
            "OMARCHY_MACHINE_OWNER": "mina",
            "OMARCHY_RECOVERY_APP": "/var/db/test/Recovery.app",
            "OMARCHY_RECOVERY_MANIFEST": "/var/db/test/recovery.json",
            "OMARCHY_RECOVERY_REQUIREMENT": 'cdhash H"' + 'a' * 40 + '"',
            "DISTRO": "Omarchy",
            "OMARCHY_INSTALLER_NAME": "Probe Installer",
            "DISTRO_DOCS": "https://omarchy.org/manual/",
            "OMARCHY_RESTORE_IMAGE": "/var/db/test/omarchy-restore-image",
            "OMARCHY_RESTORE_IMAGE_REQUIREMENT": (
                'anchor apple generic and identifier "org.example.restore-image" '
                'and certificate 1[field.1.2.840.113635.100.6.2.6] '
                'and certificate leaf[field.1.2.840.113635.100.6.1.13] '
                'and certificate leaf[subject.OU] = "ABCDE12345"'),
        }

    def _run_layout(self, runtime):
        return runtime.run_layout(
            installer=self._layout_installer([]),
            free_parts=[],
            resizable_parts=[],
            stub_size=2_500_000_000,
            part_align=1_048_576,
        )

    def _build_plan(self, inventory):
        scratch = self.root / "scratch.jsonl"
        journal = Journal(str(scratch))
        journal.inspection("apple,j314s", "supported")
        journal.inventory(
            inventory["system_store_identifier"],
            inventory["candidates"],
        )
        digest = journal.plan(
            device_identifier="apple,j314s",
            layout_digest=journal.inventory_payload["layout_digest"],
            candidate_kind="free",
            source_identifier="disk0s3",
            requested_length_bytes=80_000_000_000,
            engine_version="v0.9.0-omarchy.2",
            engine_digest="sha256:" + "d" * 64,
            metadata_digest="sha256:" + "e" * 64,
            payload_digest="sha256:" + "f" * 64,
            required_human_steps=[
                "enterOneTrueRecovery",
                "authenticateMachineOwner",
            ],
        )
        payload = journal.plan_payload
        return SimpleNamespace(
            plan_digest=digest,
            device_identifier=payload["device_identifier"],
            store_identifier=payload["store_identifier"],
            layout_digest=payload["layout_digest"],
            candidate_kind=payload["candidate_kind"],
            source_identifier=payload["source_identifier"],
            offset_bytes=payload["offset_bytes"],
            length_bytes=payload["length_bytes"],
            minimum_install_bytes=40_000_000_000,
            minimum_container_bytes=0,
            engine_version=payload["engine_version"],
            engine_digest=payload["engine_digest"],
            metadata_digest=payload["metadata_digest"],
            payload_digest=payload["payload_digest"],
            required_human_steps=tuple(payload["required_human_steps"]),
        )

    def _build_repair_plan(self, inventory):
        scratch = self.root / "repair-scratch.jsonl"
        journal = Journal(str(scratch))
        journal.inspection("apple,j314s", "supported")
        journal.inventory(
            inventory["system_store_identifier"],
            inventory["candidates"],
        )
        digest = journal.plan(
            device_identifier="apple,j314s",
            layout_digest=journal.inventory_payload["layout_digest"],
            candidate_kind="repair",
            source_identifier="disk0s2",
            requested_length_bytes=137_438_953_472,
            engine_version="v0.9.0-omarchy.7",
            engine_digest="sha256:" + "d" * 64,
            metadata_digest="sha256:" + "e" * 64,
            payload_digest="sha256:" + "f" * 64,
            repair_manifest_digest="sha256:" + "7" * 64,
            required_human_steps=["authenticateMachineOwner"],
        )
        payload = journal.plan_payload
        return SimpleNamespace(
            operation="repair-installed-system",
            plan_digest=digest,
            device_identifier=payload["device_identifier"],
            store_identifier=payload["store_identifier"],
            layout_digest=payload["layout_digest"],
            candidate_kind=payload["candidate_kind"],
            source_identifier=payload["source_identifier"],
            offset_bytes=payload["offset_bytes"],
            length_bytes=payload["length_bytes"],
            minimum_install_bytes=137_438_953_472,
            minimum_container_bytes=0,
            candidate_identity_digest="sha256:" + "9" * 64,
            engine_version=payload["engine_version"],
            engine_digest=payload["engine_digest"],
            metadata_digest=payload["metadata_digest"],
            payload_digest=payload["payload_digest"],
            repair_manifest_digest=payload["repair_manifest_digest"],
            required_human_steps=tuple(payload["required_human_steps"]),
        )

    def _copy_inventory(self):
        return {
            "system_store_identifier": self.inventory[
                "system_store_identifier"
            ],
            "candidates": [dict(self.inventory["candidates"][0])],
        }

    def _build_resize_plan(self, inventory):
        scratch = self.root / "resize-scratch.jsonl"
        journal = Journal(str(scratch))
        journal.inspection("apple,j314s", "supported")
        journal.inventory(
            inventory["system_store_identifier"],
            inventory["candidates"],
        )
        digest = journal.plan(
            device_identifier="apple,j314s",
            layout_digest=journal.inventory_payload["layout_digest"],
            candidate_kind="resize",
            source_identifier="disk0s2",
            requested_length_bytes=80_000_000_000,
            engine_version="v0.9.0-omarchy.2",
            engine_digest="sha256:" + "d" * 64,
            metadata_digest="sha256:" + "e" * 64,
            payload_digest="sha256:" + "f" * 64,
            required_human_steps=[
                "enterOneTrueRecovery",
                "authenticateMachineOwner",
            ],
        )
        payload = journal.plan_payload
        return SimpleNamespace(
            plan_digest=digest,
            device_identifier=payload["device_identifier"],
            store_identifier=payload["store_identifier"],
            layout_digest=payload["layout_digest"],
            candidate_kind=payload["candidate_kind"],
            source_identifier=payload["source_identifier"],
            offset_bytes=payload["offset_bytes"],
            length_bytes=payload["length_bytes"],
            minimum_install_bytes=40_000_000_000,
            minimum_container_bytes=320_000_000_000,
            engine_version=payload["engine_version"],
            engine_digest=payload["engine_digest"],
            metadata_digest=payload["metadata_digest"],
            payload_digest=payload["payload_digest"],
            required_human_steps=tuple(payload["required_human_steps"]),
        )

    def _write_execution_inputs(self, plan=None):
        plan = self.plan if plan is None else plan
        request = {
            "format": 1,
            "operation": "install",
            "plan_digest": plan.plan_digest,
            "device_identifier": plan.device_identifier,
            "store_identifier": plan.store_identifier,
            "layout_digest": plan.layout_digest,
            "candidate_kind": plan.candidate_kind,
            "source_identifier": plan.source_identifier,
            "offset_bytes": plan.offset_bytes,
            "length_bytes": plan.length_bytes,
            "engine_version": plan.engine_version,
            "required_human_steps": list(plan.required_human_steps),
        }
        identity = {
            "format": 1,
            "binding_digest": "sha256:" + "b" * 64,
            "trust_root_fingerprint": "sha256:" + "a" * 64,
            "catalog_sequence": 41,
            "catalog_payload_digest": "sha256:" + "c" * 64,
            "plan_digest": plan.plan_digest,
            "engine_digest": plan.engine_digest,
            "metadata_digest": plan.metadata_digest,
            "payload_digest": plan.payload_digest,
        }
        for path, payload in (
            (self.root / "request.json", request),
            (self.root / "identity.json", identity),
        ):
            if path.exists():
                path.chmod(0o600)
            path.write_text(
                json.dumps(payload, sort_keys=True, separators=(",", ":")),
                encoding="utf-8",
            )
            path.chmod(0o400)

    def _seed_plan(self, path, inventory, plan):
        journal = Journal(str(path))
        journal.inspection(plan.device_identifier, "supported")
        journal.inventory(
            inventory["system_store_identifier"],
            inventory["candidates"],
        )
        digest = journal.plan(
            device_identifier=plan.device_identifier,
            layout_digest=plan.layout_digest,
            candidate_kind=plan.candidate_kind,
            source_identifier=plan.source_identifier,
            requested_length_bytes=plan.length_bytes,
            engine_version=plan.engine_version,
            engine_digest=plan.engine_digest,
            metadata_digest=plan.metadata_digest,
            payload_digest=plan.payload_digest,
            required_human_steps=list(plan.required_human_steps),
        )
        self.assertEqual(digest, plan.plan_digest)
        return journal


if __name__ == "__main__":
    unittest.main()
