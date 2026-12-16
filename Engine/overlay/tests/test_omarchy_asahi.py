# SPDX-License-Identifier: MIT
import io
from contextlib import contextmanager
import hashlib
import json
import os
import plistlib
from pathlib import Path
from types import SimpleNamespace
import sys
import subprocess
import tempfile
import re
import shutil
import time
import subprocess
import unittest
from unittest.mock import patch
import zipfile


class FakeOSInstaller:
    def __init__(self, dutil, data, template):
        self.min_recommended_size = template.get("minimum_size", 64 * GIB)
        self.min_size = template.get("floor_size", self.min_recommended_size)
        self.name = template.get("default_os_name", "Omarchy")
        self.needs_firmware = False
        self.idata_targets = []
        self.efi_part = SimpleNamespace(uuid="ABCDEF")
        self.calls = []
        self.template = template

    def partition_disk(self, name, size):
        self.calls.append(("partition_disk", name, size))
        self.part_info = [
            SimpleNamespace(name="disk0s5", uuid="EFI-UUID", offset=10 * GIB, size=500 * 1024**2),
            SimpleNamespace(name="disk0s6", uuid="BOOT-UUID", offset=11 * GIB, size=2 * GIB),
            SimpleNamespace(name="disk0s7", uuid="ROOT-UUID", offset=13 * GIB, size=32 * GIB),
        ]
        self.efi_part = self.part_info[0]

    def install(self, installer):
        self.calls.append(("install", installer))
        icon = self.template.get("icon")
        if icon:
            Path(installer.icon_path).write_bytes(self.pkg.read(icon))
        for partition, info in zip(self.template["partitions"], self.part_info):
            if partition.get("image"):
                self.install_raw_image(partition["image"], info)


class FakeStubInstaller:
    def __init__(self, sysinfo, dutil, osinfo):
        self.calls = []
        self.recovery = tempfile.TemporaryDirectory()
        self.osi = SimpleNamespace(
            vgid="11111111-2222-3333-4444-555555555555",
            sys_volume="System",
            recovery=self.recovery.name,
            preboot_vgid="66666666-7777-8888-9999-AAAAAAAAAAAA",
        )
        # Where the real stub writes the Recovery setup that Omarchy replaces.
        self.step2_sh = os.path.join(self.recovery.name, "step2.sh")
        self.icon_path = dutil.stub_icon_path
        self.boot_obj_path = os.path.join(self.recovery.name, "boot.bin")

    def load_ipsw(self, ipsw):
        self.calls.append(("load_ipsw", ipsw))

    def load_identity(self):
        self.bootcaches = {"bless2": {}}

    def collect_firmware(self, pkg):
        self.calls.append(("collect_firmware", pkg))

    def prepare_volume(self, part):
        self.calls.append(("prepare_volume", part.name))

    def check_volume(self, part=None):
        if part is not None:
            self.calls.append(("check_volume", part.name))
            return
        self.calls.append(("check_volume",))

    def install_files(self, current_os):
        self.calls.append(("install_files", current_os))
        # As the real stub does, with the plain image older firmware ships.
        image = Path(self.osi.recovery, self.osi.vgid, "usr/standalone/firmware/arm64eBaseSystem.dmg")
        image.parent.mkdir(parents=True, exist_ok=True)
        image.write_bytes(b"plain recovery image")

    def collect_installer_data(self, path):
        self.calls.append(("collect_installer_data", path))
        Path(path, "stub_info.json").write_text(json.dumps({"vgid": self.osi.vgid}))

    def prepare_for_bless(self):
        self.calls.append(("prepare_for_bless",))

    def prepare_for_step2(self):
        self.calls.append(("prepare_for_step2",))


sys.modules["asahi_firmware"] = SimpleNamespace(
    core=SimpleNamespace(FWPackage=object),
)
sys.modules["osinstall"] = SimpleNamespace(OSInstaller=FakeOSInstaller, psize=lambda value: int(value[:-2]) * 1024**3 if value.endswith("GB") else int(value[:-1]))
sys.modules["stub"] = SimpleNamespace(StubInstaller=FakeStubInstaller)
sys.modules.setdefault(
    "util",
    SimpleNamespace(align_down=lambda value, align: value - value % align),
)
sys.path.insert(
    0,
    str(Path(__file__).resolve().parents[1] / "src"),
)

sys.path.insert(0, str(Path(__file__).resolve().parent))
from macho_fixture import macho_stage1  # noqa: E402
import omarchy_apple_aea  # noqa: E402
from omarchy_asahi import (  # noqa: E402
    _collect_neo_radios,
    _collect_neo_touch_id,
    STEP2_SCRIPT,
    AsahiAdapterError,
    AsahiInPlaceRepairAdapter,
    AsahiStage1Adapter,
    OmarchyOSInstaller,
    MAX_CONFINED_STAGE2_BYTES,
    ConfinedStage1,
    board_stage1,
    confined_stage1,
    esp_board_layout,
    fill_aurora_stage1,
    fill_macho_stage1,
    install_board_stage1,
    install_esp_board_layout,
    stub_installer,
    verify_default_boot,
)


GIB = 1024**3


class DefaultBootVerificationTests(unittest.TestCase):
    group = "11111111-2222-3333-4444-555555555555"

    def verify(self, selected_group, output=None):
        payload = plistlib.dumps({"Boot Volume": "/dev/disk8s1"}) if output is None else output
        dutil = SimpleNamespace(get=lambda *args: {"APFSVolumeGroupID": selected_group})
        with patch("omarchy_asahi.subprocess.run", return_value=SimpleNamespace(stdout=payload)):
            verify_default_boot(dutil, self.group)

    def test_selected_group_is_verified(self):
        self.verify(self.group)

    def test_successful_command_with_other_group_is_rejected(self):
        with self.assertRaisesRegex(AsahiAdapterError, "not confirmed"):
            self.verify("AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")

    def test_missing_or_malformed_selection_is_rejected(self):
        for output in (b"not a plist", plistlib.dumps({})):
            with self.subTest(output=output), self.assertRaisesRegex(AsahiAdapterError, "not confirmed"):
                self.verify(self.group, output)


class ESPTreeExtractionTests(unittest.TestCase):
    def test_tree_without_directory_entries_or_with_late_directories(self):
        for explicit_directories in (False, True):
            with self.subTest(explicit_directories=explicit_directories):
                with tempfile.TemporaryDirectory() as temporary:
                    root = Path(temporary)
                    payload = root / "payload.zip"
                    files = {
                        "esp/EFI/BOOT/BOOTAA64.EFI": b"limine",
                        "esp/aurora/recovery/Omarchy Installer.app/Contents/MacOS/OmarchyRecovery": b"app",
                        "esp/m1n1/boot.bin": b"stage2",
                    }
                    with zipfile.ZipFile(payload, "w") as archive:
                        for name, data in files.items():
                            archive.writestr(name, data)
                        if explicit_directories:
                            archive.writestr("esp/EFI/BOOT/", b"")
                    with zipfile.ZipFile(payload) as archive:
                        installer = OmarchyOSInstaller(None, {}, {})
                        installer.pkg = archive
                        installer.path = lambda name: name

                        # Exercise the inherited extractor's file-writing
                        # contract: it opens files without creating parents.
                        def inherited_extract(instance, source, destination):
                            for name, data in files.items():
                                target = Path(destination) / name.removeprefix(source + "/")
                                with target.open("wb") as output:
                                    output.write(instance.pkg.read(name))

                        with patch.object(FakeOSInstaller, "extract_tree", inherited_extract, create=True):
                            installer.extract_tree("esp", root / "fresh-esp")
                    for name, data in files.items():
                        target = root / "fresh-esp" / name.removeprefix("esp/")
                        self.assertEqual(target.read_bytes(), data)


class AsahiStage1AdapterTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.metadata = self.root / "installer_data.json"
        self.payload = self.root / "payload.zip"
        self._write_metadata()
        with zipfile.ZipFile(self.payload, "w") as archive:
            archive.writestr("omarchy-volume.icns", b"omarchy-icon")
            archive.writestr("esp/m1n1/boot.bin", "m1n1")
            archive.writestr("esp/EFI/BOOT/BOOTAA64.EFI", "grub")
            archive.writestr("boot.img", b"b" * 4096)
            archive.writestr("root.img", b"r" * 4096)
        self.installed_esp = self.root / "installed-esp"
        self.installed_stub_icon = self.root / ".VolumeIcon.icns"
        (self.installed_esp / "m1n1").mkdir(parents=True)
        (self.installed_esp / "m1n1/boot.bin").write_bytes(b"m1n1")
        (self.installed_esp / "EFI/BOOT").mkdir(parents=True)
        (self.installed_esp / "EFI/BOOT/BOOTAA64.EFI").write_bytes(b"grub")
        self.raw_images = {
            "disk0s6": b"b" * 4096,
            "disk0s7": b"r" * 4096,
        }
        self.free = FakePart(
            "disk0s3",
            offset=400 * GIB,
            size=100 * GIB,
            free=True,
            part_type="Free space",
        )
        self.plan = SimpleNamespace(
            plan_digest="a" * 64,
            candidate_kind="free",
            source_identifier="disk0s3",
            offset_bytes=self.free.offset,
            length_bytes=80 * GIB,
            minimum_container_bytes=0,
        )

    def tearDown(self):
        self.temporary.cleanup()

    def test_helper_native_template_overrides_legacy_payload_metadata(self):
        installer = FakeInstaller(FakeDiskUtil([[self.free]]))
        adapter = self._adapter(installer)
        adapter.recovery_app = "/private/job/Recovery.app"
        adapter.recovery_manifest = "/private/job/recovery.json"
        adapter.recovery_requirement = 'cdhash H"' + 'a' * 40 + '"'
        adapter.authorized_owner = "mina"
        with patch("omarchy_asahi.omarchy_recovery.validate_source") as validate, patch(
            "omarchy_asahi.omarchy_recovery.source_bootstrap"
        ) as bootstrap:
            bootstrap.return_value = {"ownerUUIDs": ["original owner"]}
            adapter.preflight(self.plan)
        self.assertTrue(adapter.native_recovery_gui)
        self.assertNotIn("recovery_gui", adapter.template)
        validate.assert_called_once_with(
            adapter.recovery_app, adapter.recovery_manifest,
            requirement=adapter.recovery_requirement,
        )
        bootstrap.assert_called_once_with(installer.dutil, installer.cur_os, "mina")
        adapter.prepare_target(self.plan)
        with patch("omarchy_asahi.omarchy_recovery.stage") as stage:
            adapter.install_stub_and_esp(self.plan)
        self.assertEqual(stage.call_args.kwargs, {
            "source_os": installer.cur_os, "app_source": adapter.recovery_app,
            "manifest_path": adapter.recovery_manifest,
            "requirement": adapter.recovery_requirement, "authorized_owner": "mina",
            "expected_bootstrap": {"ownerUUIDs": ["original owner"]},
            "boot_mode": "raw",
        })

    def test_image_native_template_wins_over_installer_template(self):
        metadata = self._target_metadata()
        metadata["recovery_gui"] = "omarchy-native-v1"
        self._write_metadata([metadata])
        installer = FakeInstaller(FakeDiskUtil([[self.free]]))
        adapter = self._adapter(installer)
        adapter.recovery_app = "/private/job/Recovery.app"
        adapter.recovery_manifest = "/private/job/recovery.json"
        adapter.recovery_requirement = 'cdhash H"' + 'a' * 40 + '"'
        with patch("omarchy_asahi.omarchy_recovery.validate_source") as helper, patch(
            "omarchy_asahi.omarchy_recovery.validate_payload"
        ) as image:
            adapter.preflight(self.plan)
        helper.assert_not_called()
        image.assert_called_once()
        self.assertTrue(adapter.native_recovery_gui)
        self.assertFalse(adapter.use_helper_recovery)
        adapter.prepare_target(self.plan)
        with patch("omarchy_asahi.omarchy_recovery.stage") as stage:
            adapter.install_stub_and_esp(self.plan)
        self.assertIsNone(stage.call_args.kwargs["app_source"])
        self.assertIsNone(stage.call_args.kwargs["manifest_path"])

    def test_removal_records_precede_recovery_staging(self):
        import omarchy_recovery
        metadata = self._target_metadata()
        metadata["recovery_gui"] = "omarchy-native-v1"
        self._write_metadata([metadata])
        installer = FakeInstaller(FakeDiskUtil([[self.free]]))
        adapter = self._adapter(installer)
        with patch("omarchy_asahi.omarchy_recovery.validate_payload"):
            adapter.preflight(self.plan)
        adapter.prepare_target(self.plan)
        with tempfile.TemporaryDirectory() as work, tempfile.TemporaryDirectory() as esp_asahi:
            adapter.osins.idata_targets = [esp_asahi]
            previous = os.getcwd()
            os.chdir(work)
            try:
                Path("installer.log").write_text("New partition: before staging\n")
                with patch("omarchy_asahi.omarchy_recovery.stage") as stage:
                    stage.side_effect = omarchy_recovery.RecoveryError("staging failed")
                    with self.assertRaises(omarchy_recovery.RecoveryError):
                        adapter.install_stub_and_esp(self.plan)
                    self.assertEqual(
                        json.loads(Path(esp_asahi, "stub_info.json").read_text()),
                        {"vgid": installer.ins.osi.vgid})
                    self.assertEqual(Path(esp_asahi, "installer.log").read_text(),
                                     "New partition: before staging\n")

                    # A successful staging refreshes the log with its own lines.
                    stage.side_effect = None
                    Path("installer.log").write_text("New partition: after staging\n")
                    adapter.install_stub_and_esp(self.plan)
                    self.assertEqual(Path(esp_asahi, "installer.log").read_text(),
                                     "New partition: after staging\n")
                    self.assertEqual(sorted(os.listdir(esp_asahi)),
                                     ["installer.log", "stub_info.json"])
            finally:
                os.chdir(previous)

    def test_partition_receipt_precedes_every_payload_write(self):
        installer = FakeInstaller(FakeDiskUtil([[self.free]]))
        adapter = self._adapter(installer)
        adapter.preflight(self.plan)
        adapter.prepare_target(self.plan)
        receipts = []
        adapter.bind_receipts(lambda name, data: receipts.append((name, json.loads(data))))
        with patch.object(adapter.osins, "install", side_effect=OSError("download failed")):
            with self.assertRaisesRegex(OSError, "download failed"):
                adapter.install_stub_and_esp(self.plan)
        stub = adapter.target_part
        self.assertEqual(receipts, [("partitions", {
            "plan_digest": self.plan.plan_digest,
            "partitions": [
                {"uuid": stub.uuid.upper(), "offset_bytes": stub.offset, "size_bytes": stub.size},
                {"uuid": "EFI-UUID", "offset_bytes": 10 * GIB, "size_bytes": 500 * 1024**2},
                {"uuid": "BOOT-UUID", "offset_bytes": 11 * GIB, "size_bytes": 2 * GIB},
                {"uuid": "ROOT-UUID", "offset_bytes": 13 * GIB, "size_bytes": 32 * GIB},
            ],
        })])

    def test_esp_appledouble_sidecars_are_removed_before_staging(self):
        import omarchy_recovery
        metadata = self._target_metadata()
        metadata["recovery_gui"] = "omarchy-native-v1"
        self._write_metadata([metadata])
        installer = FakeInstaller(FakeDiskUtil([[self.free]]))
        adapter = self._adapter(installer)
        with patch("omarchy_asahi.omarchy_recovery.validate_payload"):
            adapter.preflight(self.plan)
        adapter.prepare_target(self.plan)
        esp = Path(installer.dutil.mount("disk0s5"))
        sidecar = omarchy_recovery.APPLEDOUBLE_MAGIC.ljust(4096, b"\0")
        seen = []

        def stage(*args, **kwargs):
            seen.extend(p.name for p in esp.rglob("._*"))

        def install(_):
            (esp / "m1n1").mkdir(exist_ok=True)
            (esp / "m1n1/boot.bin").write_bytes(b"m1n1")
            (esp / "m1n1/._boot.bin").write_bytes(sidecar)
            (esp / "._m1n1").write_bytes(sidecar)
            (esp / "._unrelated").write_bytes(b"not appledouble")

        with patch.object(adapter.osins, "install", side_effect=install), patch(
            "omarchy_asahi.omarchy_recovery.stage", side_effect=stage
        ), patch.object(adapter, "_installed_evidence", return_value=b"{}"):
            adapter.install_stub_and_esp(self.plan)
        self.assertEqual(seen, ["._unrelated"])
        self.assertEqual(sorted(p.name for p in esp.rglob("._*")), ["._unrelated"])

    def test_invalid_helper_template_or_source_owner_stops_before_disk_calls(self):
        import omarchy_recovery
        for failed in ("template", "owner"):
            installer = FakeInstaller(FakeDiskUtil([[self.free]]))
            adapter = self._adapter(installer)
            adapter.recovery_app = "/private/job/Recovery.app"
            adapter.recovery_manifest = "/private/job/recovery.json"
            adapter.recovery_requirement = "fixed identity"
            with patch("omarchy_asahi.omarchy_recovery.validate_source") as validate, patch(
                "omarchy_asahi.omarchy_recovery.source_bootstrap"
            ) as bootstrap:
                (validate if failed == "template" else bootstrap).side_effect = omarchy_recovery.RecoveryError("rejected")
                with self.assertRaisesRegex(AsahiAdapterError, "native Recovery preflight failed"):
                    adapter.preflight(self.plan)
            self.assertIsNone(adapter.osins)
            self.assertFalse(adapter.preflight_complete)
            self.assertIsNone(adapter.template)

    def test_preflight_accepts_the_partition_floor(self):
        metadata = self._target_metadata()
        metadata["floor_size"] = 40 * GIB
        metadata["minimum_size"] = 64 * GIB
        self._write_metadata([metadata])
        self.plan.length_bytes = 50 * GIB
        adapter = self._adapter(FakeInstaller(FakeDiskUtil([[self.free]])))

        adapter.preflight(self.plan)

        self.assertTrue(adapter.preflight_complete)

    def test_image_board_scope_is_checked_before_partitioning(self):
        for board, allowed, excluded in [("j700ap", None, ["j700ap"]),
                                         ("j314sap", ["j700ap"], [])]:
            with self.subTest(board=board):
                metadata = self._target_metadata()
                metadata.update(allowed_device_classes=allowed, excluded_device_classes=excluded)
                self._write_metadata([metadata])
                installer = FakeInstaller(FakeDiskUtil([[self.free]]))
                installer.sysinfo.device_class = board
                adapter = self._adapter(installer)
                with self.assertRaisesRegex(AsahiAdapterError, "not qualified"):
                    adapter.preflight(self.plan)
                self.assertFalse(adapter.preflight_complete)
                self.assertEqual(installer.dutil.add_calls, [])

    def test_native_recovery_contract_requires_app_before_disk_changes(self):
        metadata = self._target_metadata()
        metadata["recovery_gui"] = "omarchy-native-v1"
        self._write_metadata([metadata])
        dutil = FakeDiskUtil([[self.free]])
        adapter = self._adapter(FakeInstaller(dutil))
        with self.assertRaisesRegex(AsahiAdapterError, "Recovery payload is incomplete"):
            adapter.preflight(self.plan)
        self.assertFalse(adapter.preflight_complete)
        self.assertEqual(dutil.add_calls, [])

    def test_partial_helper_template_contract_stops_before_disk_calls(self):
        for key, value in (("recovery_app", "/private/job/Recovery.app"),
                           ("recovery_manifest", "/private/job/recovery.json"),
                           ("recovery_requirement", "pinned identity")):
            installer = FakeInstaller(FakeDiskUtil([[self.free]]))
            adapter = self._adapter(installer)
            setattr(adapter, key, value)
            with self.subTest(key=key), self.assertRaisesRegex(
                    AsahiAdapterError, "incomplete helper Recovery template contract"):
                adapter.preflight(self.plan)
            self.assertIsNone(adapter.template)
            self.assertEqual(installer.dutil.add_calls, [])

    def test_embedded_layout_recovery_app_is_refused_before_partitioning(self):
        files = {
            "Contents/Info.plist": plistlib.dumps({
                "OmarchyRecoveryBuildMode": "recovery", "CFBundleExecutable": "OmarchyRecovery",
            }),
            "Contents/MacOS/OmarchyRecovery": b"old embedded-layout app",
        }
        prefix = "esp/aurora/recovery/"
        manifest = {"schema": 1, "buildMode": "recovery", "files": {
            name: {"sha256": hashlib.sha256(data).hexdigest(), "bytes": len(data)}
            for name, data in files.items()
        }}
        with zipfile.ZipFile(self.payload, "a") as archive:
            for name, data in files.items():
                archive.writestr(prefix + "Omarchy Installer.app/" + name, data)
            archive.writestr(prefix + "omarchy-recovery-app.json", json.dumps(manifest))
        metadata = self._target_metadata()
        metadata["recovery_gui"] = "omarchy-native-v1"
        self._write_metadata([metadata])
        dutil = FakeDiskUtil([[self.free]])
        adapter = self._adapter(FakeInstaller(dutil))
        with self.assertRaisesRegex(AsahiAdapterError, "data layout"):
            adapter.preflight(self.plan)
        self.assertFalse(adapter.preflight_complete)
        self.assertEqual(dutil.add_calls, [])

    def test_unknown_recovery_contract_is_not_silently_ignored(self):
        metadata = self._target_metadata()
        metadata["recovery_gui"] = "not-a-real-build"
        self._write_metadata([metadata])
        adapter = self._adapter(FakeInstaller(FakeDiskUtil([[self.free]])))
        with self.assertRaisesRegex(AsahiAdapterError, "unknown Recovery GUI contract"):
            adapter.preflight(self.plan)

    def test_preflight_rejects_an_extent_below_the_partition_floor(self):
        metadata = self._target_metadata()
        metadata["floor_size"] = 40 * GIB
        self._write_metadata([metadata])
        self.plan.length_bytes = 30 * GIB
        adapter = self._adapter(FakeInstaller(FakeDiskUtil([[self.free]])))

        with self.assertRaisesRegex(
            AsahiAdapterError,
            "smaller than Asahi minimum",
        ):
            adapter.preflight(self.plan)

    def _on_26_6_2(self):
        installer = FakeInstaller(FakeDiskUtil([[self.free]]))
        installer.ipsw = SimpleNamespace(version="26.6.2")
        return installer

    def test_a_26_6_2_air_payload_without_the_j613_stage1_is_refused_before_disk_changes(self):
        installer = self._on_26_6_2()
        adapter = self._adapter(installer)

        with self.assertRaisesRegex(AsahiAdapterError, "stage1-j613.bin"):
            adapter.preflight(self.plan)

        self.assertFalse(adapter.preflight_complete)
        self.assertEqual(installer.dutil.add_calls, [])

    def test_a_26_6_2_air_boots_through_the_filled_j613_stage1(self):
        with zipfile.ZipFile(self.payload, "a") as archive:
            archive.writestr("esp/aurora/stage1-j613.bin", j700_stage1())
        (self.installed_esp / "aurora").mkdir()
        (self.installed_esp / "aurora/stage1-j613.bin").write_bytes(j700_stage1())
        installer = self._on_26_6_2()
        adapter = self._adapter(installer)

        adapter.preflight(self.plan)
        adapter.prepare_target(self.plan)
        partition_disk = adapter.osins.partition_disk
        def with_a_real_esp_uuid(name, size):
            partition_disk(name, size)
            adapter.osins.efi_part.uuid = "180190F8-0000-4000-8000-000000000000"
        adapter.osins.partition_disk = with_a_real_esp_uuid
        adapter.install_stub_and_esp(self.plan)

        boot_object = Path(installer.ins.boot_obj_path).read_bytes()
        self.assertTrue(boot_object.startswith(b"m1n1 j700 stage 1"))
        self.assertIn(b"180190f8-0000-4000-8000-000000000000", boot_object)
        self.assertIn(b";m1n1/boot.bin", boot_object)

    def _common_payload(self, stage1=None, stage2=b"common stage2"):
        with zipfile.ZipFile(self.payload) as archive:
            entries = {name: archive.read(name) for name in archive.namelist()}
        entries["esp/aurora/stage1.bin"] = j700_stage1(window=5000) if stage1 is None else stage1
        entries["esp/m1n1/boot.bin"] = stage2
        with zipfile.ZipFile(self.payload, "w") as archive:
            for name, data in entries.items():
                archive.writestr(name, data)

    def test_generic_image_preflights_neo_without_legacy_board_payloads(self):
        self._common_payload()
        metadata = self._target_metadata()
        metadata["aurora_stage1"] = {
            "kind": "common-raw-v1",
            "qualified_machines": {"j700ap": ["14.8.3"]},
        }
        self._write_metadata([metadata])
        installer = FakeInstaller(FakeDiskUtil([[self.free]]))
        installer.sysinfo.device_class = "j700ap"
        adapter = self._adapter(installer)
        adapter.preflight(self.plan)
        self.assertTrue(adapter.preflight_complete)
        self.assertEqual(installer.dutil.add_calls, [])

    def test_generic_image_requires_explicit_board_and_firmware_qualification(self):
        self._common_payload()
        for contract in (None, {"kind": "common-raw-v1", "qualified_machines": {
            "j700ap": ["26.6.2"]}}):
            metadata = self._target_metadata()
            if contract is not None:
                metadata["aurora_stage1"] = contract
            self._write_metadata([metadata])
            installer = FakeInstaller(FakeDiskUtil([[self.free]]))
            installer.sysinfo.device_class = "j700ap"
            adapter = self._adapter(installer)
            with self.assertRaises(AsahiAdapterError):
                adapter.preflight(self.plan)
            self.assertEqual(installer.dutil.add_calls, [])

    def test_generic_image_rejects_invalid_boot_objects_before_disk_changes(self):
        for stage1, stage2 in ((b"invalid", b"stage2"), (j700_stage1(), b"")):
            with self.subTest(stage1=stage1[:10], stage2=stage2):
                self._common_payload(stage1, stage2)
                installer = FakeInstaller(FakeDiskUtil([[self.free]]))
                installer.sysinfo.device_class = "j700ap"
                adapter = self._adapter(installer)
                with self.assertRaises(AsahiAdapterError):
                    adapter.preflight(self.plan)
                self.assertFalse(adapter.preflight_complete)
                self.assertEqual(installer.dutil.add_calls, [])

    def _neo_payload(self, stage2=b"m1n1 neo"):
        with zipfile.ZipFile(self.payload, "a") as archive:
            archive.writestr("esp/aurora/stage1-j700.bin", j700_stage1())
            if stage2 is not None:
                archive.writestr("esp/m1n1/boot-j700.bin", stage2)
        # As extract_tree leaves the ESP: every payload member under its own name.
        (self.installed_esp / "aurora").mkdir()
        (self.installed_esp / "aurora/stage1-j700.bin").write_bytes(j700_stage1())
        if stage2 is not None:
            (self.installed_esp / "m1n1/boot-j700.bin").write_bytes(stage2)

    def _install_on(self, device_class):
        installer = FakeInstaller(FakeDiskUtil([[self.free]]))
        installer.sysinfo.device_class = device_class
        adapter = self._adapter(installer)
        adapter.preflight(self.plan)
        target = adapter.prepare_target(self.plan)
        partition_disk = adapter.osins.partition_disk
        def with_a_real_esp_uuid(name, size):
            partition_disk(name, size)
            adapter.osins.efi_part.uuid = "180190F8-0000-4000-8000-000000000000"
        adapter.osins.partition_disk = with_a_real_esp_uuid
        return target, adapter.install_stub_and_esp(self.plan)

    def _retry_on(self, device_class, target, evidence):
        retry = self._retry_adapter(target, evidence)
        retry.installer.sysinfo.device_class = device_class
        retry.preflight(self.plan)
        return retry

    def test_a_neo_payload_without_its_stage2_is_refused_before_disk_changes(self):
        self._neo_payload(stage2=None)
        installer = FakeInstaller(FakeDiskUtil([[self.free]]))
        installer.sysinfo.device_class = "j700ap"
        adapter = self._adapter(installer)

        with self.assertRaisesRegex(AsahiAdapterError, "no esp/m1n1/boot-j700.bin for the MacBook Neo"):
            adapter.preflight(self.plan)

        self.assertFalse(adapter.preflight_complete)
        self.assertEqual(installer.dutil.add_calls, [])
        self.assertEqual(installer.dutil.resize_calls, [])

    def test_a_neo_payload_with_an_empty_stage2_is_refused_before_disk_changes(self):
        self._neo_payload(stage2=b"")
        installer = FakeInstaller(FakeDiskUtil([[self.free]]))
        installer.sysinfo.device_class = "j700ap"
        adapter = self._adapter(installer)

        with self.assertRaisesRegex(AsahiAdapterError, "empty esp/m1n1/boot-j700.bin"):
            adapter.preflight(self.plan)

        self.assertEqual(installer.dutil.add_calls, [])

    def test_a_neo_boots_its_own_stage2_as_m1n1_boot_bin(self):
        self._neo_payload()

        target, evidence = self._install_on("j700ap")

        self.assertEqual((self.installed_esp / "m1n1/boot.bin").read_bytes(), b"m1n1 neo")
        self.assertFalse((self.installed_esp / "m1n1/boot-j700.bin").exists())
        retry = self._retry_on("j700ap", target, evidence)
        retry.validate_installed_checkpoint(self.plan, target, evidence)

    def test_the_neo_esp_recheck_rejects_the_generic_stage2(self):
        self._neo_payload()
        target, evidence = self._install_on("j700ap")
        # Same size as the Neo's, so only the content comparison can tell.
        (self.installed_esp / "m1n1/boot.bin").write_bytes(b"m1n1 m13")

        retry = self._retry_on("j700ap", target, evidence)
        with self.assertRaisesRegex(AsahiAdapterError, "differs from payload"):
            retry.validate_installed_checkpoint(self.plan, target, evidence)

    def test_the_neo_esp_recheck_rejects_a_leftover_neo_stage2(self):
        self._neo_payload()
        target, evidence = self._install_on("j700ap")
        (self.installed_esp / "m1n1/boot-j700.bin").write_bytes(b"m1n1 neo")

        retry = self._retry_on("j700ap", target, evidence)
        with self.assertRaisesRegex(AsahiAdapterError, "dropped member"):
            retry.validate_installed_checkpoint(self.plan, target, evidence)

    def test_other_macs_drop_the_neo_stage2_from_the_esp(self):
        self._neo_payload()

        target, evidence = self._install_on("j613ap")

        self.assertEqual((self.installed_esp / "m1n1/boot.bin").read_bytes(), b"m1n1")
        self.assertFalse((self.installed_esp / "m1n1/boot-j700.bin").exists())
        retry = self._retry_on("j613ap", target, evidence)
        retry.validate_installed_checkpoint(self.plan, target, evidence)
        (self.installed_esp / "m1n1/boot-j700.bin").write_bytes(b"m1n1 neo")
        with self.assertRaisesRegex(AsahiAdapterError, "dropped member"):
            retry.validate_installed_checkpoint(self.plan, target, evidence)

    def test_a_payload_without_the_neo_stage2_installs_unchanged_on_other_macs(self):
        for device_class in ("j613ap", "j314s"):
            with self.subTest(device_class=device_class):
                target, evidence = self._install_on(device_class)

                self.assertEqual(
                    sorted(str(path.relative_to(self.installed_esp))
                           for path in self.installed_esp.rglob("*") if path.is_file()),
                    ["EFI/BOOT/BOOTAA64.EFI", "m1n1/boot.bin"],
                )
                self.assertEqual(json.loads(evidence)["populated_partitions"][0]["installed_bytes"], 8)

    def test_free_extent_runs_exact_upstream_stage_one_primitives(self):
        dutil = FakeDiskUtil([[self.free]])
        dutil.get = lambda *args: {"APFSVolumeGroupID": "11111111-2222-3333-4444-555555555555"}
        installer = FakeInstaller(dutil)
        adapter = self._adapter(installer)

        adapter.preflight(self.plan)
        target_evidence = json.loads(adapter.prepare_target(self.plan))
        installed_evidence = json.loads(
            adapter.install_stub_and_esp(self.plan)
        )
        with patch.dict(
            os.environ,
            {"OMARCHY_MACHINE_OWNER": "mina"},
        ), patch(
            "omarchy_asahi.sys.stdin",
            SimpleNamespace(buffer=io.BytesIO(b"owner-password\n")),
        ), patch(
            "omarchy_asahi.subprocess.run",
        ) as run:
            run.return_value.stdout = plistlib.dumps({"Boot Volume": "/dev/disk0s4"})
            recovery_evidence = json.loads(
                adapter.prepare_recovery_handoff(self.plan)
            )

        self.assertEqual(installer.chosen_firmware, None)
        self.assertEqual(
            installer.ins.calls[0],
            ("load_ipsw", installer.ipsw),
        )
        self.assertEqual(
            dutil.add_calls,
            [("disk0s3", "apfs", "Omarchy", 2 * GIB)],
        )
        self.assertEqual(
            target_evidence["partition_identifier"],
            "disk0s4",
        )
        self.assertEqual(installed_evidence["apfs_vgid"], "11111111-2222-3333-4444-555555555555")
        self.assertEqual(installed_evidence["efi_partition"], "efi-uuid")
        self.assertEqual(
            installed_evidence["startup_volume_icon"],
            {
                "content_sha256": hashlib.sha256(b"omarchy-icon").hexdigest(),
                "installed_bytes": 12,
                "member": "omarchy-volume.icns",
                "verification": "stub-file-sha256",
            },
        )
        self.assertEqual(
            [item["partition_identifier"] for item in installed_evidence["populated_partitions"]],
            ["disk0s5", "disk0s6", "disk0s7"],
        )
        self.assertEqual(
            [item["installed_bytes"] for item in installed_evidence["populated_partitions"]],
            [8, 4096, 4096],
        )
        self.assertEqual(
            [item["verification"] for item in installed_evidence["populated_partitions"]],
            ["copied-tree-sha256", "raw-prefix-sha256", "source-sha256-write-flushed-v1"],
        )
        self.assertEqual(
            installed_evidence["populated_partitions"][1]["content_sha256"],
            hashlib.sha256(b"b" * 4096).hexdigest(),
        )
        self.assertEqual(
            recovery_evidence["outcome"],
            "awaiting_recovery",
        )
        self.assertLess(
            installer.ins.calls.index(("prepare_for_bless",)),
            installer.ins.calls.index(("prepare_for_step2",)),
        )
        run.assert_any_call(
            [
                "/usr/sbin/bless",
                "--setBoot",
                "--device",
                "/dev/System",
                "--user",
                "mina",
                "--stdinpass",
            ],
            input=b"owner-password\n",
            check=True,
            stdout=-3,
            stderr=-3,
        )
        self.assertEqual(run.call_count, 2)
        self.assertEqual(run.call_args.args[0], ["/usr/sbin/bless", "--getBoot", "--plist"])

    def test_recovery_handoff_rejects_missing_owner_before_bless(self):
        adapter = self._adapter(FakeInstaller(FakeDiskUtil([[self.free]])))
        adapter.preflight(self.plan)

        with patch.dict(os.environ, {}, clear=True), patch(
            "omarchy_asahi.subprocess.run",
        ) as run:
            with self.assertRaisesRegex(
                AsahiAdapterError,
                "machine owner is unavailable",
            ):
                adapter.prepare_recovery_handoff(self.plan)

        run.assert_not_called()

    def test_resize_uses_only_approved_container_and_minimum(self):
        source = FakePart(
            "disk0s2",
            offset=1 * GIB,
            size=500 * GIB,
            free=False,
        )
        resized_free = FakePart(
            "disk0s3",
            offset=421 * GIB,
            size=80 * GIB,
            free=True,
            part_type="Free space",
        )
        plan = SimpleNamespace(
            **{
                **self.plan.__dict__,
                "candidate_kind": "resize",
                "source_identifier": "disk0s2",
                "offset_bytes": resized_free.offset,
                "minimum_container_bytes": 320 * GIB,
            }
        )
        dutil = FakeDiskUtil([[source], [resized_free]])
        adapter = self._adapter(FakeInstaller(dutil))

        adapter.preflight(plan)
        adapter.prepare_target(plan)

        self.assertEqual(
            dutil.resize_calls,
            [("disk0s2", 420 * GIB)],
        )
        self.assertEqual(dutil.add_calls[0][0], "disk0s3")

    def test_preflight_stage_runs_validation_once_and_hands_off_to_prepare_target(self):
        source = FakePart(
            "disk0s2",
            offset=1 * GIB,
            size=500 * GIB,
            free=False,
        )
        resized_free = FakePart(
            "disk0s3",
            offset=421 * GIB,
            size=80 * GIB,
            free=True,
            part_type="Free space",
        )
        plan = SimpleNamespace(
            **{
                **self.plan.__dict__,
                "candidate_kind": "resize",
                "source_identifier": "disk0s2",
                "offset_bytes": resized_free.offset,
                "minimum_container_bytes": 320 * GIB,
            }
        )
        dutil = FakeDiskUtil([[source], [source], [resized_free]])
        installer = FakeInstaller(dutil)
        adapter = self._adapter(installer)

        adapter.preflight(plan)
        adapter.preflight_stage("prepare_target", plan)
        # check_cur_os() can invoke `diskutil apfs updatePreboot` (a Preboot
        # mutation), so it must NOT run before apfs_preparation_started.
        self.assertEqual(installer.check_cur_os_calls, 0)
        self.assertEqual(dutil.round, 1)
        self.assertEqual(dutil.resize_calls, [])
        self.assertEqual(dutil.add_calls, [])

        adapter.prepare_target(plan)
        self.assertEqual(installer.check_cur_os_calls, 1)
        # Fresh live refresh right after check_cur_os() before resizeContainer,
        # plus post-resize refresh before addPartition.
        self.assertEqual(dutil.round, 3)
        self.assertEqual(dutil.resize_calls, [("disk0s2", 420 * GIB)])
        self.assertEqual(dutil.add_calls[0][0], "disk0s3")

        # Missing primary macOS fails read-only inside preflight_stage.
        missing_os_installer = FakeInstaller(FakeDiskUtil([[source]]))
        missing_os_installer.cur_os = None
        missing_adapter = self._adapter(missing_os_installer)
        missing_adapter.preflight(plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "unable to determine primary macOS",
        ):
            missing_adapter.preflight_stage("prepare_target", plan)
        self.assertEqual(missing_os_installer.check_cur_os_calls, 0)

    def test_unconditional_double_shrink_guard_rejects_already_shrunk_source(self):
        # Source was already shrunk by 80 GiB (500 GiB -> 420 GiB), so
        # source.offset + source.size - plan.length_bytes != plan.offset_bytes.
        already_shrunk = FakePart(
            "disk0s2",
            offset=1 * GIB,
            size=420 * GIB,
            free=False,
        )
        plan = SimpleNamespace(
            **{
                **self.plan.__dict__,
                "candidate_kind": "resize",
                "source_identifier": "disk0s2",
                "offset_bytes": 421 * GIB,
                "minimum_container_bytes": 320 * GIB,
            }
        )
        dutil = FakeDiskUtil([[already_shrunk]])
        adapter = self._adapter(FakeInstaller(dutil))
        adapter.preflight(plan)

        with self.assertRaisesRegex(
            AsahiAdapterError,
            "approved source geometry changed",
        ):
            adapter.preflight_stage("prepare_target", plan)
        self.assertEqual(dutil.resize_calls, [])

        with self.assertRaisesRegex(
            AsahiAdapterError,
            "approved source geometry changed",
        ):
            adapter.prepare_target(plan)
        self.assertEqual(dutil.resize_calls, [])

        # If an external shrink completes after preflight_stage (or during
        # check_cur_os), prepare_target's live refresh rejects it before resize.
        original = FakePart(
            "disk0s2",
            offset=1 * GIB,
            size=500 * GIB,
            free=False,
            uuid="ORIG-UUID",
        )
        dutil2 = FakeDiskUtil([[original], [already_shrunk]])
        adapter2 = self._adapter(FakeInstaller(dutil2))
        adapter2.preflight(plan)
        adapter2.preflight_stage("prepare_target", plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "approved disk layout changed before mutation",
        ):
            adapter2.prepare_target(plan)
        self.assertEqual(dutil2.resize_calls, [])

        # A recreated container with identical offset/size but a new UUID is
        # also caught by prepare_target's post-check_cur_os live refresh.
        recreated = FakePart(
            "disk0s2",
            offset=1 * GIB,
            size=500 * GIB,
            free=False,
            uuid="RECREATED-UUID",
        )
        dutil_recreated = FakeDiskUtil([[original], [recreated]])
        adapter_recreated = self._adapter(FakeInstaller(dutil_recreated))
        adapter_recreated.preflight(plan)
        adapter_recreated.preflight_stage("prepare_target", plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "approved disk layout changed before mutation",
        ):
            adapter_recreated.prepare_target(plan)
        self.assertEqual(dutil_recreated.resize_calls, [])

        # A trapped APFS container (CapacityCeiling != partition size), missing
        # APFS container metadata (container=None), OR missing APFSContainerUUID
        # (even when ContainerReference is present) is rejected before
        # resizeContainer and before addPartition on free plans.
        trapped = FakePart(
            "disk0s2",
            offset=1 * GIB,
            size=500 * GIB,
            free=False,
            uuid="11111111-1111-4111-8111-111111111111",
            container={
                "APFSContainerUUID": "22222222-2222-4222-8222-222222222222",
                "CapacityCeiling": 420 * GIB,
            },
        )
        dutil_trapped = FakeDiskUtil([[trapped]])
        adapter_trapped = self._adapter(FakeInstaller(dutil_trapped))
        adapter_trapped.preflight(plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "APFS container capacity does not match partition size",
        ):
            adapter_trapped.preflight_stage("prepare_target", plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "APFS container capacity does not match partition size",
        ):
            adapter_trapped.prepare_target(plan)
        self.assertEqual(dutil_trapped.resize_calls, [])

        missing_uuid = FakePart(
            "disk0s2",
            offset=1 * GIB,
            size=500 * GIB,
            free=False,
            uuid="11111111-1111-4111-8111-111111111111",
            container={
                "ContainerReference": "disk3",
                "CapacityCeiling": 500 * GIB,
            },
        )
        dutil_missing_uuid = FakeDiskUtil([[missing_uuid]])
        adapter_missing_uuid = self._adapter(FakeInstaller(dutil_missing_uuid))
        adapter_missing_uuid.preflight(plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "APFS container UUID is unavailable",
        ):
            adapter_missing_uuid.preflight_stage("prepare_target", plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "APFS container UUID is unavailable",
        ):
            adapter_missing_uuid.prepare_target(plan)
        self.assertEqual(dutil_missing_uuid.resize_calls, [])

        missing_container = FakePart(
            "disk0s2",
            offset=1 * GIB,
            size=500 * GIB,
            free=False,
            uuid="ORIG-UUID",
            container=None,
        )
        for target_plan, parts_round in (
            (plan, [missing_container]),
            (self.plan, [missing_container, self.free]),
        ):
            dutil_missing = FakeDiskUtil([parts_round])
            adapter_missing = self._adapter(FakeInstaller(dutil_missing))
            adapter_missing.preflight(target_plan)
            with self.assertRaisesRegex(
                AsahiAdapterError,
                "APFS container capacity is unavailable",
            ):
                adapter_missing.preflight_stage("prepare_target", target_plan)
            with self.assertRaisesRegex(
                AsahiAdapterError,
                "APFS container capacity is unavailable",
            ):
                adapter_missing.prepare_target(target_plan)
            self.assertEqual(dutil_missing.resize_calls, [])
            self.assertEqual(dutil_missing.add_calls, [])

        dutil_free_trapped = FakeDiskUtil([[trapped, self.free]])
        adapter_free_trapped = self._adapter(FakeInstaller(dutil_free_trapped))
        adapter_free_trapped.preflight(self.plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "APFS container capacity does not match partition size",
        ):
            adapter_free_trapped.prepare_target(self.plan)
        self.assertEqual(dutil_free_trapped.add_calls, [])

        # Free-path layout mutation between preflight_stage and prepare_target
        # is rejected before addPartition.
        moved_free = FakePart(
            "disk0s3",
            offset=self.free.offset + GIB,
            size=self.free.size,
            free=True,
            part_type="Free space",
        )
        dutil_free_changed = FakeDiskUtil([[self.free], [moved_free]])
        adapter_free_changed = self._adapter(FakeInstaller(dutil_free_changed))
        adapter_free_changed.preflight(self.plan)
        adapter_free_changed.preflight_stage("prepare_target", self.plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "approved disk layout changed before mutation",
        ):
            adapter_free_changed.prepare_target(self.plan)
        self.assertEqual(dutil_free_changed.add_calls, [])

    def test_prepare_target_clean_abort_and_live_limits_preflight(self):
        source = FakePart(
            "disk0s2",
            offset=1 * GIB,
            size=500 * GIB,
            free=False,
            uuid="11111111-1111-4111-8111-111111111111",
            container={
                "APFSContainerUUID": "22222222-2222-4222-8222-222222222222",
                "CapacityCeiling": 500 * GIB,
            },
        )
        resize_plan = SimpleNamespace(
            **{
                **self.plan.__dict__,
                "candidate_kind": "resize",
                "source_identifier": "disk0s2",
                "offset_bytes": 421 * GIB,
                "minimum_container_bytes": 320 * GIB,
            }
        )

        def make_mac_installer(dutil, admin_users=("alice",), login_user="alice"):
            installer = FakeInstaller(dutil)
            installer.cur_os = SimpleNamespace(admin_users=list(admin_users))
            installer.sysinfo = SimpleNamespace(
                device_class="j613ap",
                boot_mode="macOS",
                login_user=login_user,
            )
            return installer

        # 1. Read-only preflight_stage queries live APFS resize limits and
        #    rejects snapshot/minimum-size or size mismatches BEFORE intent.
        class LimitsDiskUtil(FakeDiskUtil):
            def __init__(self, rounds, limits_rounds):
                super().__init__(rounds)
                self._limits_rounds = list(limits_rounds)
                self.limits_calls = []

            def get_resize_limits(self, name):
                self.limits_calls.append(name)
                index = min(len(self.limits_calls) - 1, len(self._limits_rounds) - 1)
                value = self._limits_rounds[index]
                if isinstance(value, BaseException):
                    raise value
                return value

        dutil_min_pref = LimitsDiskUtil(
            [[source]],
            [
                {
                    "CurrentSize": 500 * GIB,
                    "ContainerCurrentSize": 500 * GIB,
                    "MinimumSizeNoGuard": 350 * GIB,
                    "MinimumSizePreferred": 430 * GIB,
                }
            ],
        )
        adapter_min_pref = self._adapter(make_mac_installer(dutil_min_pref))
        adapter_min_pref.preflight(resize_plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "resize would cross the approved minimum",
        ):
            adapter_min_pref.preflight_stage("prepare_target", resize_plan)
        self.assertEqual(dutil_min_pref.limits_calls, ["disk0s2"])
        self.assertEqual(dutil_min_pref.resize_calls, [])

        dutil_limits_err = LimitsDiskUtil(
            [[source]],
            [subprocess.CalledProcessError(1, ["diskutil"])],
        )
        adapter_limits_err = self._adapter(make_mac_installer(dutil_limits_err))
        adapter_limits_err.preflight(resize_plan)
        with self.assertRaises(subprocess.CalledProcessError):
            adapter_limits_err.preflight_stage("prepare_target", resize_plan)
        self.assertEqual(dutil_limits_err.resize_calls, [])

        # Snapshot/minimum drift occurring between preflight_stage and
        # resizeContainer is caught before mutation_attempted -> clean abort!
        dutil_limits_drift = LimitsDiskUtil(
            [[source], [source]],
            [
                {
                    "CurrentSize": 500 * GIB,
                    "ContainerCurrentSize": 500 * GIB,
                    "MinimumSizeNoGuard": 300 * GIB,
                    "MinimumSizePreferred": 320 * GIB,
                },
                {
                    "CurrentSize": 500 * GIB,
                    "ContainerCurrentSize": 500 * GIB,
                    "MinimumSizeNoGuard": 425 * GIB,
                    "MinimumSizePreferred": 420 * GIB,
                },
            ],
        )
        adapter_limits_drift = self._adapter(make_mac_installer(dutil_limits_drift))
        adapter_limits_drift.preflight(resize_plan)
        adapter_limits_drift.preflight_stage("prepare_target", resize_plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "resize would cross the approved minimum",
        ):
            adapter_limits_drift.prepare_target(resize_plan)
        self.assertEqual(dutil_limits_drift.resize_calls, [])
        self.assertTrue(
            adapter_limits_drift.consume_clean_abort("prepare_target", resize_plan)
        )
        self.assertFalse(
            adapter_limits_drift.consume_clean_abort("prepare_target", resize_plan)
        )

        # Invalid second limits reading (MinimumSizePreferred == 0 or > source.size)
        # OR a diskutil missing get_resize_limits MUST reject with zero resize calls.
        for bad_min in (0, source.size + 1):
            dutil_bad_min = LimitsDiskUtil(
                [[source], [source]],
                [
                    {
                        "CurrentSize": 500 * GIB,
                        "ContainerCurrentSize": 500 * GIB,
                        "MinimumSizeNoGuard": 300 * GIB,
                        "MinimumSizePreferred": 320 * GIB,
                    },
                    {
                        "CurrentSize": 500 * GIB,
                        "ContainerCurrentSize": 500 * GIB,
                        "MinimumSizePreferred": bad_min,
                    },
                ],
            )
            adapter_bad_min = self._adapter(make_mac_installer(dutil_bad_min))
            adapter_bad_min.preflight(resize_plan)
            adapter_bad_min.preflight_stage("prepare_target", resize_plan)
            with self.assertRaisesRegex(
                AsahiAdapterError,
                "approved APFS resize limits are unavailable",
            ):
                adapter_bad_min.prepare_target(resize_plan)
            self.assertEqual(dutil_bad_min.resize_calls, [])
            self.assertTrue(
                adapter_bad_min.consume_clean_abort("prepare_target", resize_plan)
            )

        class NoLimitsDiskUtil(FakeDiskUtil):
            get_resize_limits = None

        dutil_no_limits = NoLimitsDiskUtil([[source], [source]])
        adapter_no_limits = self._adapter(make_mac_installer(dutil_no_limits))
        adapter_no_limits.preflight(resize_plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "approved APFS resize limits are unavailable",
        ):
            adapter_no_limits.preflight_stage("prepare_target", resize_plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "approved APFS resize limits are unavailable",
        ):
            adapter_no_limits.prepare_target(resize_plan)
        self.assertEqual(dutil_no_limits.resize_calls, [])

        # 2. ANY failure once resizeContainer starts — even returncode == 1 with
        #    identical partition geometry — MUST fail closed (never clean abort).
        class FailingResizeDiskUtil(FakeDiskUtil):
            def __init__(self, rounds, error):
                super().__init__(rounds)
                self._error = error

            def resizeContainer(self, name, size):
                self.resize_calls.append((name, size))
                raise self._error

        for returncode in (1, -9):
            dutil_fail = FailingResizeDiskUtil(
                [[source], [source], [source]],
                subprocess.CalledProcessError(returncode, ["diskutil"]),
            )
            adapter_fail = self._adapter(make_mac_installer(dutil_fail))
            adapter_fail.preflight(resize_plan)
            adapter_fail.preflight_stage("prepare_target", resize_plan)
            with self.assertRaises(subprocess.CalledProcessError):
                adapter_fail.prepare_target(resize_plan)
            self.assertFalse(
                adapter_fail.consume_clean_abort("prepare_target", resize_plan)
            )

        # 3. ANY failure once addPartition starts (free, resize, or replace)
        #    MUST fail closed.
        class FailingAddDiskUtil(FakeDiskUtil):
            def addPartition(self, name, fs_type, label, size):
                self.add_calls.append((name, fs_type, label, size))
                raise subprocess.CalledProcessError(1, ["diskutil"])

        resized_free = FakePart(
            "disk0s3",
            offset=421 * GIB,
            size=80 * GIB,
            free=True,
            part_type="Free space",
        )
        dutil_add_after_resize = FailingAddDiskUtil(
            [[source], [source], [resized_free]]
        )
        adapter_after_resize = self._adapter(
            make_mac_installer(dutil_add_after_resize)
        )
        adapter_after_resize.preflight(resize_plan)
        adapter_after_resize.preflight_stage("prepare_target", resize_plan)
        with self.assertRaises(subprocess.CalledProcessError):
            adapter_after_resize.prepare_target(resize_plan)
        self.assertFalse(
            adapter_after_resize.consume_clean_abort("prepare_target", resize_plan)
        )

        dutil_free_fail = FailingAddDiskUtil(
            [[source, self.free], [source, self.free], [source, self.free]]
        )
        adapter_free_fail = self._adapter(make_mac_installer(dutil_free_fail))
        adapter_free_fail.preflight(self.plan)
        adapter_free_fail.preflight_stage("prepare_target", self.plan)
        with self.assertRaises(subprocess.CalledProcessError):
            adapter_free_fail.prepare_target(self.plan)
        self.assertFalse(
            adapter_free_fail.consume_clean_abort("prepare_target", self.plan)
        )

        # 4. Layout drift or unreadable _refresh_parts() inside prepare_target
        #    MUST fail closed (no rollback when disk state changed or could not
        #    be re-verified against the preflight snapshot). Pre-mutation
        #    refusals whose fresh post-failure snapshot still matches the
        #    preflight snapshot authorize clean abort unless preboot_may_mutate
        #    or replace applies.
        moved = FakePart(
            "disk0s2",
            offset=1 * GIB,
            size=420 * GIB,
            free=False,
            uuid="11111111-1111-4111-8111-111111111111",
        )
        dutil_drift = FakeDiskUtil([[source], [moved], [moved]])
        adapter_drift = self._adapter(make_mac_installer(dutil_drift))
        adapter_drift.preflight(resize_plan)
        adapter_drift.preflight_stage("prepare_target", resize_plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "approved disk layout changed before mutation",
        ):
            adapter_drift.prepare_target(resize_plan)
        self.assertEqual(dutil_drift.resize_calls, [])
        self.assertFalse(
            adapter_drift.consume_clean_abort("prepare_target", resize_plan)
        )

        # Transient A -> B -> A partition-list flicker MUST ALSO fail closed
        # once prepare_target positively observed conflicting disk geometry.
        dutil_aba_drift = FakeDiskUtil([[source], [moved], [source]])
        adapter_aba_drift = self._adapter(make_mac_installer(dutil_aba_drift))
        adapter_aba_drift.preflight(resize_plan)
        adapter_aba_drift.preflight_stage("prepare_target", resize_plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "approved disk layout changed before mutation",
        ):
            adapter_aba_drift.prepare_target(resize_plan)
        self.assertEqual(dutil_aba_drift.resize_calls, [])
        self.assertFalse(
            adapter_aba_drift.consume_clean_abort("prepare_target", resize_plan)
        )

        # Conflicting ContainerCurrentSize from get_resize_limits MUST fail
        # closed even when get_partitions() still reports the original 500 GiB.
        dutil_container_mismatch = LimitsDiskUtil(
            [[source], [source], [source]],
            [
                {
                    "CurrentSize": 500 * GIB,
                    "ContainerCurrentSize": 500 * GIB,
                    "MinimumSizeNoGuard": 300 * GIB,
                    "MinimumSizePreferred": 320 * GIB,
                },
                {
                    "CurrentSize": 500 * GIB,
                    "ContainerCurrentSize": 420 * GIB,
                    "MinimumSizeNoGuard": 300 * GIB,
                    "MinimumSizePreferred": 320 * GIB,
                },
            ],
        )
        adapter_container_mismatch = self._adapter(
            make_mac_installer(dutil_container_mismatch)
        )
        adapter_container_mismatch.preflight(resize_plan)
        adapter_container_mismatch.preflight_stage("prepare_target", resize_plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "approved APFS container capacity does not match partition size",
        ):
            adapter_container_mismatch.prepare_target(resize_plan)
        self.assertEqual(dutil_container_mismatch.resize_calls, [])
        self.assertFalse(
            adapter_container_mismatch.consume_clean_abort(
                "prepare_target", resize_plan
            )
        )

        # A non-int float CapacityCeiling on the post-failure verification
        # refresh MUST be rejected (not treated as equal to the int ceiling).
        float_ceiling_source = FakePart(
            "disk0s2",
            offset=1 * GIB,
            size=500 * GIB,
            free=False,
            uuid="11111111-1111-4111-8111-111111111111",
            container={
                "APFSContainerUUID": "22222222-2222-4222-8222-222222222222",
                "CapacityCeiling": float(500 * GIB),
            },
        )
        dutil_float_ceiling = LimitsDiskUtil(
            [[source], [source], [float_ceiling_source]],
            [
                {
                    "CurrentSize": 500 * GIB,
                    "ContainerCurrentSize": 500 * GIB,
                    "MinimumSizeNoGuard": 300 * GIB,
                    "MinimumSizePreferred": 320 * GIB,
                },
                {
                    "CurrentSize": 500 * GIB,
                    "ContainerCurrentSize": 500 * GIB,
                    "MinimumSizeNoGuard": 425 * GIB,
                    "MinimumSizePreferred": 420 * GIB,
                },
            ],
        )
        adapter_float_ceiling = self._adapter(
            make_mac_installer(dutil_float_ceiling)
        )
        adapter_float_ceiling.preflight(resize_plan)
        adapter_float_ceiling.preflight_stage("prepare_target", resize_plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "resize would cross the approved minimum",
        ):
            adapter_float_ceiling.prepare_target(resize_plan)
        self.assertEqual(dutil_float_ceiling.resize_calls, [])
        self.assertFalse(
            adapter_float_ceiling.consume_clean_abort("prepare_target", resize_plan)
        )

        class FailingSecondRefreshDiskUtil(FakeDiskUtil):
            def __init__(self, rounds):
                super().__init__(rounds)
                self._calls = 0

            def get_partitions(self, *args, **kwargs):
                self._calls += 1
                if self._calls >= 2:
                    raise RuntimeError("diskutil list failed")
                return super().get_partitions(*args, **kwargs)

        dutil_refresh_fail = FailingSecondRefreshDiskUtil([[source]])
        adapter_refresh_fail = self._adapter(make_mac_installer(dutil_refresh_fail))
        adapter_refresh_fail.preflight(resize_plan)
        adapter_refresh_fail.preflight_stage("prepare_target", resize_plan)
        with self.assertRaisesRegex(RuntimeError, "diskutil list failed"):
            adapter_refresh_fail.prepare_target(resize_plan)
        self.assertEqual(dutil_refresh_fail.resize_calls, [])
        self.assertFalse(
            adapter_refresh_fail.consume_clean_abort("prepare_target", resize_plan)
        )

        class TightOnSecondLimitsDiskUtil(FakeDiskUtil):
            def __init__(self, rounds):
                super().__init__(rounds)
                self._limit_calls = 0

            def get_resize_limits(self, name):
                self._limit_calls += 1
                if self._limit_calls >= 2:
                    return {"MinimumSizePreferred": 450 * GIB}
                return {"MinimumSizePreferred": 200 * GIB}

        dutil_verified_clean = TightOnSecondLimitsDiskUtil(
            [[source], [source], [source]]
        )
        adapter_verified_clean = self._adapter(make_mac_installer(dutil_verified_clean))
        adapter_verified_clean.preflight(resize_plan)
        adapter_verified_clean.preflight_stage("prepare_target", resize_plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "resize would cross the approved minimum",
        ):
            adapter_verified_clean.prepare_target(resize_plan)
        self.assertEqual(dutil_verified_clean.resize_calls, [])
        self.assertTrue(
            adapter_verified_clean.consume_clean_abort("prepare_target", resize_plan)
        )

        dutil_preboot = TightOnSecondLimitsDiskUtil([[source], [source], [source]])
        adapter_preboot = self._adapter(
            make_mac_installer(dutil_preboot, admin_users=("alice",), login_user="bob")
        )
        adapter_preboot.preflight(resize_plan)
        adapter_preboot.preflight_stage("prepare_target", resize_plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "resize would cross the approved minimum",
        ):
            adapter_preboot.prepare_target(resize_plan)
        self.assertFalse(
            adapter_preboot.consume_clean_abort("prepare_target", resize_plan)
        )

        replace_plan = SimpleNamespace(
            **{**self.plan.__dict__, "candidate_kind": "replace"}
        )
        moved_free = FakePart(
            "disk0s3",
            offset=self.free.offset + GIB,
            size=self.free.size,
            free=True,
            part_type="Free space",
        )
        dutil_replace_drift = FakeDiskUtil(
            [[source, self.free], [source, moved_free], [source, moved_free]]
        )
        adapter_replace_drift = self._adapter(make_mac_installer(dutil_replace_drift))
        adapter_replace_drift.preflight(replace_plan)
        adapter_replace_drift.preflight_stage("prepare_target", replace_plan)
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "approved disk layout changed before mutation",
        ):
            adapter_replace_drift.prepare_target(replace_plan)
        self.assertFalse(
            adapter_replace_drift.consume_clean_abort("prepare_target", replace_plan)
        )

    def test_changed_free_extent_is_rejected_before_partition_creation(self):
        changed = FakePart(
            "disk0s3",
            offset=self.free.offset + GIB,
            size=self.free.size,
            free=True,
            part_type="Free space",
        )
        dutil = FakeDiskUtil([[changed]])
        adapter = self._adapter(FakeInstaller(dutil))
        adapter.preflight(self.plan)

        with self.assertRaisesRegex(
            AsahiAdapterError,
            "approved free extent changed",
        ):
            adapter.prepare_target(self.plan)

        self.assertEqual(dutil.add_calls, [])

    def test_retry_reconciles_the_exact_prepared_apfs_partition(self):
        prepared = FakePart(
            "disk0s4",
            offset=self.plan.offset_bytes,
            size=2 * GIB,
            free=False,
        )
        adapter = self._adapter(FakeInstaller(FakeDiskUtil([[prepared]])))
        adapter.preflight(self.plan)

        evidence = json.loads(adapter.install_stub_and_esp(self.plan))

        self.assertEqual(evidence["plan_digest"], self.plan.plan_digest)
        self.assertIn(("prepare_volume", "disk0s4"), adapter.installer.ins.calls)

    def test_installed_image_read_back_rejects_changed_partition_bytes(self):
        dutil = FakeDiskUtil([[self.free]])
        adapter = self._adapter(FakeInstaller(dutil))
        adapter.preflight(self.plan)
        adapter.prepare_target(self.plan)
        adapter.install_stub_and_esp(self.plan)
        self.raw_images["disk0s6"] = b"x" * 4096

        with self.assertRaisesRegex(
            AsahiAdapterError,
            "installed content does not match payload",
        ):
            adapter._installed_evidence(self.plan)

    def test_fast_root_is_not_reread_but_retry_detects_corruption(self):
        adapter = self._adapter(FakeInstaller(FakeDiskUtil([[self.free]])))
        adapter.preflight(self.plan)
        target = adapter.prepare_target(self.plan)
        read = adapter.raw_partition_opener
        def boot_only(name):
            self.assertNotEqual(name, "disk0s7")
            return read(name)
        adapter.raw_partition_opener = boot_only
        evidence = adapter.install_stub_and_esp(self.plan)
        self.raw_images["disk0s7"] = b"x" * 4096
        retry = self._retry_adapter(target, evidence)
        retry.preflight(self.plan)
        with self.assertRaisesRegex(AsahiAdapterError, "does not match payload"):
            retry.validate_installed_checkpoint(self.plan, target, evidence)

    def test_thorough_mode_reads_root(self):
        adapter = self._adapter(FakeInstaller(FakeDiskUtil([[self.free]])))
        adapter.full_readback = True
        adapter.preflight(self.plan)
        adapter.prepare_target(self.plan)
        evidence = json.loads(adapter.install_stub_and_esp(self.plan))
        self.assertEqual(evidence["populated_partitions"][-1]["verification"],
                         "raw-prefix-sha256")
        self.raw_images["disk0s7"] = b"x" * 4096
        with self.assertRaisesRegex(AsahiAdapterError, "does not match payload"):
            adapter._installed_evidence(self.plan)

    def test_oversized_image_fails_before_disk_mutation(self):
        metadata = json.loads(self.metadata.read_text())
        metadata["os_list"][0]["partitions"][1]["size"] = "1024B"
        self.metadata.chmod(0o600)
        self.metadata.write_text(json.dumps(metadata))
        self.metadata.chmod(0o400)
        installer = FakeInstaller(FakeDiskUtil([[self.free]]))
        adapter = self._adapter(installer)
        with self.assertRaisesRegex(AsahiAdapterError, "exceeds partition capacity"):
            adapter.preflight(self.plan)
        self.assertEqual(installer.dutil.resize_calls, [])
        self.assertFalse(adapter.preflight_complete)

    def test_preflight_does_not_expand_the_package(self):
        adapter = self._adapter(FakeInstaller(FakeDiskUtil([[self.free]])))
        with patch.object(zipfile.ZipFile, "testzip", side_effect=AssertionError("expanded")):
            adapter.preflight(self.plan)

    def test_recovery_retry_revalidates_exact_installed_checkpoint(self):
        initial = self._adapter(FakeInstaller(FakeDiskUtil([[self.free]])))
        initial.preflight(self.plan)
        target_evidence = initial.prepare_target(self.plan)
        installed_evidence = initial.install_stub_and_esp(self.plan)
        retry = self._retry_adapter(target_evidence, installed_evidence)

        retry.preflight(self.plan)
        retry.validate_installed_checkpoint(
            self.plan,
            target_evidence,
            installed_evidence,
        )

        self.assertEqual(retry.installer.dutil.resize_calls, [])
        self.assertEqual(retry.installer.dutil.add_calls, [])
        self.assertIn(
            ("check_volume", "disk0s4"),
            retry.installer.ins.calls,
        )

    def test_recovery_retry_rejects_changed_partition_identity(self):
        initial = self._adapter(FakeInstaller(FakeDiskUtil([[self.free]])))
        initial.preflight(self.plan)
        target_evidence = initial.prepare_target(self.plan)
        installed_evidence = initial.install_stub_and_esp(self.plan)
        retry = self._retry_adapter(
            target_evidence,
            installed_evidence,
            changed_partition="disk0s7",
        )
        retry.preflight(self.plan)

        with self.assertRaisesRegex(
            AsahiAdapterError,
            "installed partition identity changed",
        ):
            retry.validate_installed_checkpoint(
                self.plan,
                target_evidence,
                installed_evidence,
            )

        self.assertEqual(retry.installer.dutil.resize_calls, [])
        self.assertEqual(retry.installer.dutil.add_calls, [])

    def test_duplicate_target_metadata_is_rejected(self):
        target = self._target_metadata()
        self._write_metadata([target, dict(target)])
        adapter = self._adapter(FakeInstaller(FakeDiskUtil([[self.free]])))

        with self.assertRaisesRegex(
            AsahiAdapterError,
            "exactly one Omarchy full-OS target",
        ):
            adapter.preflight(self.plan)

    def test_validation_only_uefi_target_is_not_an_install_target(self):
        target = self._target_metadata()
        target["omarchy_target"] = "apple-silicon-uefi"
        self._write_metadata([target])
        adapter = self._adapter(FakeInstaller(FakeDiskUtil([[self.free]])))

        with self.assertRaisesRegex(
            AsahiAdapterError,
            "exactly one Omarchy full-OS target",
        ):
            adapter.preflight(self.plan)

    def test_missing_startup_volume_icon_is_rejected_before_mutation(self):
        target = self._target_metadata()
        target.pop("icon")
        self._write_metadata([target])
        adapter = self._adapter(FakeInstaller(FakeDiskUtil([[self.free]])))

        with self.assertRaisesRegex(
            AsahiAdapterError,
            "invalid Omarchy Startup Options icon metadata",
        ):
            adapter.preflight(self.plan)

    def test_metadata_symlink_and_unprepared_adapter_are_rejected(self):
        link = self.root / "metadata-link.json"
        link.symlink_to(self.metadata)
        adapter = AsahiStage1Adapter(
            installer=FakeInstaller(FakeDiskUtil([[self.free]])),
            metadata_path=str(link),
            payload_path=str(self.payload),
            stub_size=2 * GIB,
        )
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "metadata is unavailable",
        ):
            adapter.preflight(self.plan)

        fresh = self._adapter(FakeInstaller(FakeDiskUtil([[self.free]])))
        with self.assertRaisesRegex(
            AsahiAdapterError,
            "preflight is required",
        ):
            fresh.prepare_target(self.plan)

    def _adapter(self, installer):
        installer.dutil.stub_icon_path = str(self.installed_stub_icon)
        installer.dutil.mount_points = {
            "disk0s5": str(self.installed_esp),
        }
        @contextmanager
        def writer(name):
            stream = io.BytesIO()
            yield stream
            self.raw_images[name] = stream.getvalue()
            stream.close()

        return AsahiStage1Adapter(
            installer=installer,
            metadata_path=str(self.metadata),
            payload_path=str(self.payload),
            stub_size=2 * GIB,
            raw_partition_writer=writer,
            image_flush=lambda stream: None,
            raw_partition_opener=lambda name: io.BytesIO(
                self.raw_images[name]
            ),
        )

    def _retry_adapter(
        self,
        target_evidence,
        installed_evidence,
        changed_partition=None,
    ):
        target = json.loads(target_evidence)
        installed = json.loads(installed_evidence)
        parts = [
            FakePart(
                target["partition_identifier"],
                offset=target["offset_bytes"],
                size=target["size_bytes"],
                free=False,
                uuid=target["uuid"],
            )
        ]
        next_offset = target["offset_bytes"] + target["size_bytes"]
        for item in installed["populated_partitions"]:
            identity = item["partition_uuid"]
            if item["partition_identifier"] == changed_partition:
                identity = "changed-uuid"
            parts.append(
                FakePart(
                    item["partition_identifier"],
                    offset=next_offset,
                    size=item["partition_size_bytes"],
                    free=False,
                    uuid=identity,
                )
            )
            next_offset += item["partition_size_bytes"]
        return self._adapter(FakeInstaller(FakeDiskUtil([parts])))

    def _target_metadata(self):
        return {
            "omarchy_target": "apple-silicon-full-os",
            "minimum_size": 64 * GIB,
            "name": "Omarchy MX Mac",
            "default_os_name": "Omarchy",
            "boot_object": "m1n1.bin",
            "next_object": "m1n1/boot.bin",
            "package": self.payload.name,
            "icon": "omarchy-volume.icns",
            "supported_fw": None,
            "partitions": [
                {
                    "name": "EFI",
                    "type": "EFI",
                    "size": "500MB",
                    "format": "fat",
                    "copy_firmware": True,
                    "copy_installer_data": True,
                    "source": "esp",
                },
                {
                    "name": "Boot",
                    "type": "Linux",
                    "size": "2GB",
                    "image": "boot.img",
                },
                {
                    "name": "Root",
                    "type": "Linux",
                    "size": "32GB",
                    "expand": True,
                    "image": "root.img",
                },
            ],
        }

    def _write_metadata(self, targets=None):
        if targets is None:
            targets = [self._target_metadata()]
        if self.metadata.exists():
            self.metadata.chmod(0o600)
        self.metadata.write_text(
            json.dumps({"os_list": targets}),
            encoding="utf-8",
        )
        self.metadata.chmod(0o400)


    # M4 and later: Stage 1 and Stage 2 by chip (omarchy_chip), not by board.

    def _m4_payload(self, *, stage1=True, shared=b"m1n1 ctxr", own=None):
        with zipfile.ZipFile(self.payload, "a") as archive:
            if stage1:
                archive.writestr("esp/aurora/stage1.macho", macho_stage1(j700_stage1()))
            if shared is not None:
                archive.writestr("esp/m1n1/boot-ctxr.bin", shared)
            if own is not None:
                archive.writestr("esp/m1n1/boot-ctxr-j713.bin", own)
        # As extract_tree leaves the ESP: every payload member under its own name.
        (self.installed_esp / "aurora").mkdir(exist_ok=True)
        if stage1:
            (self.installed_esp / "aurora/stage1.macho").write_bytes(macho_stage1(j700_stage1()))
        if shared is not None:
            (self.installed_esp / "m1n1/boot-ctxr.bin").write_bytes(shared)
        if own is not None:
            (self.installed_esp / "m1n1/boot-ctxr-j713.bin").write_bytes(own)

    def _native_recovery_metadata(self):
        metadata = self._target_metadata()
        metadata["recovery_gui"] = "omarchy-native-v1"
        self._write_metadata([metadata])

    def _on_chip(self, device_class, chip_id):
        installer = FakeInstaller(FakeDiskUtil([[self.free]]))
        installer.sysinfo.device_class = device_class
        installer.sysinfo.chip_id = chip_id
        return installer, self._adapter(installer)

    def _install_m4(self, device_class="j713ap", chip_id=0x8132):
        installer, adapter = self._on_chip(device_class, chip_id)
        with patch("omarchy_asahi.omarchy_recovery.validate_payload"):
            adapter.preflight(self.plan)
        target = adapter.prepare_target(self.plan)
        partition_disk = adapter.osins.partition_disk
        def with_a_real_esp_uuid(name, size):
            partition_disk(name, size)
            adapter.osins.efi_part.uuid = "180190F8-0000-4000-8000-000000000000"
        adapter.osins.partition_disk = with_a_real_esp_uuid
        with patch("omarchy_asahi.omarchy_recovery.stage") as stage:
            evidence = adapter.install_stub_and_esp(self.plan)
        return installer, adapter, stage, target, evidence

    def _esp_files(self):
        return sorted(str(path.relative_to(self.installed_esp))
                      for path in self.installed_esp.rglob("*") if path.is_file())

    def test_an_m4_enrolls_the_filled_macho_stage1_that_loads_the_confined_stage2(self):
        for device_class, chip_id in (("j713ap", 0x8132), ("j616sap", 0x6040), ("j616cap", 0x6041)):
            with self.subTest(device_class):
                self.setUp()
                self._m4_payload()
                self._native_recovery_metadata()
                installer, adapter, stage, target, evidence = self._install_m4(device_class, chip_id)
                boot_object = Path(installer.ins.boot_obj_path).read_bytes()
                expected = fill_macho_stage1(
                    macho_stage1(j700_stage1()), "180190f8-0000-4000-8000-000000000000", "m1n1/boot-ctxr.bin")
                self.assertEqual(boot_object, expected)
                self.assertEqual(stage.call_args.kwargs["boot_mode"], "macho")
                self.assertEqual(self._esp_files(), ["EFI/BOOT/BOOTAA64.EFI", "m1n1/boot-ctxr.bin", "m1n1/boot.bin"])
                self.assertEqual((self.installed_esp / "m1n1/boot-ctxr.bin").read_bytes(), b"m1n1 ctxr")
                self.assertEqual((self.installed_esp / "m1n1/boot.bin").read_bytes(), b"m1n1")

    def test_an_m4_takes_its_own_board_confined_stage2_when_the_payload_has_one(self):
        self._m4_payload(own=b"m1n1 j713")
        self._native_recovery_metadata()
        self._install_m4()
        self.assertEqual((self.installed_esp / "m1n1/boot-ctxr.bin").read_bytes(), b"m1n1 j713")
        self.assertFalse((self.installed_esp / "m1n1/boot-ctxr-j713.bin").exists())

    def test_an_m4_the_payload_cannot_boot_is_refused_before_disk_changes(self):
        cases = {
            "no esp/aurora/stage1.macho": dict(stage1=False),
            "no esp/m1n1/boot-ctxr.bin": dict(shared=None),
            "1 byte to 16 MiB": dict(shared=b""),
        }
        for message, payload in cases.items():
            with self.subTest(message):
                self.setUp()
                self._m4_payload(**payload)
                self._native_recovery_metadata()
                installer, adapter = self._on_chip("j713ap", 0x8132)
                with patch("omarchy_asahi.omarchy_recovery.validate_payload"), \
                        self.assertRaisesRegex(AsahiAdapterError, message):
                    adapter.preflight(self.plan)
                self.assertFalse(adapter.preflight_complete)
                self.assertEqual(installer.dutil.add_calls, [])

    def test_a_confined_stage2_larger_than_aura_s_slot_is_refused(self):
        self._m4_payload(shared=b"\0" * (MAX_CONFINED_STAGE2_BYTES + 1))
        self._native_recovery_metadata()
        installer, adapter = self._on_chip("j713ap", 0x8132)
        with patch("omarchy_asahi.omarchy_recovery.validate_payload"), \
                self.assertRaisesRegex(AsahiAdapterError, "16 MiB"):
            adapter.preflight(self.plan)
        self.assertEqual(installer.dutil.add_calls, [])

    def test_a_macho_stage1_recovery_cannot_pad_is_refused_before_any_disk_change(self):
        # expandExecuteWindow would refuse these after partitioning.
        for name, image in (("an 0x804 entry", macho_stage1(j700_stage1(), entry_offset=0x804)),
                            ("no AURALOAD", macho_stage1(j700_stage1(), load_header=None))):
            with self.subTest(name):
                self.setUp()
                with zipfile.ZipFile(self.payload, "a") as archive:
                    archive.writestr("esp/aurora/stage1.macho", image)
                    archive.writestr("esp/m1n1/boot-ctxr.bin", b"m1n1 ctxr")
                self._native_recovery_metadata()
                installer, adapter = self._on_chip("j713ap", 0x8132)
                with patch("omarchy_asahi.omarchy_recovery.validate_payload"), \
                        self.assertRaisesRegex(AsahiAdapterError, "Mach-O Stage 1 is invalid"):
                    adapter.preflight(self.plan)
                self.assertEqual(installer.dutil.add_calls, [])

    def test_a_raw_stage1_in_the_macho_slot_is_refused(self):
        with zipfile.ZipFile(self.payload, "a") as archive:
            archive.writestr("esp/aurora/stage1.macho", j700_stage1())
            archive.writestr("esp/m1n1/boot-ctxr.bin", b"m1n1 ctxr")
        self._native_recovery_metadata()
        installer, adapter = self._on_chip("j713ap", 0x8132)
        with patch("omarchy_asahi.omarchy_recovery.validate_payload"), \
                self.assertRaisesRegex(AsahiAdapterError, "Mach-O Stage 1 is invalid"):
            adapter.preflight(self.plan)

    def test_an_m4_without_the_native_recovery_is_refused(self):
        # step2.sh enrolls raw and cannot pad a Mach-O for the window.
        self._m4_payload()
        installer, adapter = self._on_chip("j713ap", 0x8132)
        with self.assertRaisesRegex(AsahiAdapterError, "needs the native Recovery"):
            adapter.preflight(self.plan)
        self.assertEqual(installer.dutil.add_calls, [])

    def test_m1_to_m3_never_receive_the_macho_stage1_or_the_confined_stage2(self):
        for device_class, chip_id in (("j613ap", 0x8122), ("j314sap", 0x6000)):
            with self.subTest(device_class):
                self.setUp()
                self._m4_payload(own=b"m1n1 j713")
                self._native_recovery_metadata()
                installer, adapter, stage, target, evidence = self._install_m4(device_class, chip_id)
                self.assertEqual(stage.call_args.kwargs["boot_mode"], "raw")
                self.assertEqual(Path(installer.ins.boot_obj_path).exists(), False)
                self.assertEqual(self._esp_files(), ["EFI/BOOT/BOOTAA64.EFI", "m1n1/boot.bin"])

    # The MacBook Neo (A18 Pro, T8140) has an execute window: an image with the
    # Mach-O Stage 1 boots it like an M4, the raw pair it also carries for older
    # engines notwithstanding.

    def test_the_neo_boots_the_macho_stage1_and_the_confined_stage2(self):
        self._neo_payload()
        self._m4_payload()
        self._native_recovery_metadata()
        installer, adapter, stage, target, evidence = self._install_m4("j700ap", 0x8140)
        boot_object = Path(installer.ins.boot_obj_path).read_bytes()
        self.assertEqual(boot_object, fill_macho_stage1(
            macho_stage1(j700_stage1()), "180190f8-0000-4000-8000-000000000000", "m1n1/boot-ctxr.bin"))
        self.assertEqual(stage.call_args.kwargs["boot_mode"], "macho")
        self.assertEqual(self._esp_files(), [
            "EFI/BOOT/BOOTAA64.EFI", "aurora/stage1-j700.bin", "m1n1/boot-ctxr.bin", "m1n1/boot.bin"])
        self.assertEqual((self.installed_esp / "m1n1/boot-ctxr.bin").read_bytes(), b"m1n1 ctxr")
        self.assertEqual((self.installed_esp / "m1n1/boot.bin").read_bytes(), b"m1n1")

        retry = self._retry_adapter(target, evidence)
        retry.installer.sysinfo.device_class = "j700ap"
        retry.installer.sysinfo.chip_id = 0x8140
        with patch("omarchy_asahi.omarchy_recovery.validate_payload"):
            retry.preflight(self.plan)
        retry.validate_installed_checkpoint(self.plan, target, evidence)
        (self.installed_esp / "m1n1/boot-j700.bin").write_bytes(b"m1n1 neo")
        with self.assertRaisesRegex(AsahiAdapterError, "dropped member"):
            retry.validate_installed_checkpoint(self.plan, target, evidence)

    def test_a_neo_never_falls_back_to_the_raw_stage1_from_an_image_with_the_macho_one(self):
        cases = {
            "no esp/m1n1/boot-ctxr.bin": (dict(shared=None), True, 0x8140),
            "1 byte to 16 MiB": (dict(shared=b""), True, 0x8140),
            "needs the native Recovery": ({}, False, 0x8140),
            "not read as one with an execute window": ({}, True, None),
        }
        for message, (payload, native, chip_id) in cases.items():
            with self.subTest(message):
                self.setUp()
                self._neo_payload()
                self._m4_payload(**payload)
                if native:
                    self._native_recovery_metadata()
                installer, adapter = self._on_chip("j700ap", chip_id)
                with patch("omarchy_asahi.omarchy_recovery.validate_payload"), \
                        self.assertRaisesRegex(AsahiAdapterError, message):
                    adapter.preflight(self.plan)
                self.assertFalse(adapter.preflight_complete)
                self.assertEqual(installer.dutil.add_calls, [])
                self.assertEqual(installer.dutil.resize_calls, [])

    def test_a_neo_keeps_its_raw_pair_on_an_image_without_the_macho_stage1(self):
        # Stable's m1n1-aurora images carry no Mach-O Stage 1: the Neo installs
        # from them as it always has, and the engine says what it gets.
        self._neo_payload()
        self._native_recovery_metadata()
        with self.assertLogs(level="WARNING") as logs:
            installer, adapter, stage, target, evidence = self._install_m4("j700ap", 0x8140)
        self.assertIn("has not been shown to deep sleep", "\n".join(logs.output))
        boot_object = Path(installer.ins.boot_obj_path).read_bytes()
        self.assertTrue(boot_object.startswith(b"m1n1 j700 stage 1"))
        self.assertIn(b";m1n1/boot.bin", boot_object)
        self.assertEqual(stage.call_args.kwargs["boot_mode"], "raw")
        self.assertEqual(self._esp_files(), ["EFI/BOOT/BOOTAA64.EFI", "aurora/stage1-j700.bin", "m1n1/boot.bin"])
        self.assertEqual((self.installed_esp / "m1n1/boot.bin").read_bytes(), b"m1n1 neo")


class AsahiInPlaceRepairAdapterTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.payload = self.root / "payload.zip"
        self.content = {
            "disk0s3": bytearray(b"stub-old"),
            "disk0s4": bytearray(b"efi-old!"),
            "disk0s5": bytearray(b"boot-old"),
            "disk0s6": bytearray(b"root-old"),
        }
        replacements = {
            "boot": b"boot-new",
            "root": b"root-new",
        }
        with zipfile.ZipFile(self.payload, "w") as archive:
            for role, content in replacements.items():
                archive.writestr(f"repair/{role}.img", content)
        self.manifest = {
            "partitions": [
                {"role": "stub", "identifier": "disk0s3"},
                {"role": "efi", "identifier": "disk0s4"},
                {"role": "boot", "identifier": "disk0s5"},
                {"role": "root", "identifier": "disk0s6"},
            ],
            "existing_content": {
                role: self._identity(self.content[identifier])
                for role, identifier in (
                    ("stub", "disk0s3"),
                    ("efi", "disk0s4"),
                    ("boot", "disk0s5"),
                    ("root", "disk0s6"),
                )
            },
            "replacement_content": {
                "stub": {
                    **self._identity(self.content["disk0s3"]),
                    "payload_member": None,
                },
                "efi": {
                    **self._identity(self.content["disk0s4"]),
                    "payload_member": None,
                },
                "boot": {
                    **self._identity(replacements["boot"]),
                    "payload_member": "repair/boot.img",
                },
                "root": {
                    **self._identity(replacements["root"]),
                    "payload_member": "repair/root.img",
                },
            },
        }
        self.disk_utility = FakeDiskUtil([[]])
        self.installer = SimpleNamespace(dutil=self.disk_utility)
        self.opened_partitions = []
        self.adapter = AsahiInPlaceRepairAdapter(
            installer=self.installer,
            manifest=self.manifest,
            metadata_path=self.root / "metadata.json",
            payload_path=self.payload,
            raw_partition_opener=self._open_partition,
            boot_policy_authorizer=lambda *_: b"authorized",
        )
        self.plan = SimpleNamespace(plan_digest="a" * 64)

    def tearDown(self):
        self.temporary.cleanup()

    def test_repair_rewrites_only_declared_content_without_partitioning(self):
        existing = json.loads(
            self.adapter.validate_existing_install(self.plan)
        )
        written = json.loads(self.adapter.rewrite_existing_content(self.plan))
        repaired = json.loads(
            self.adapter.validate_repaired_content(self.plan)
        )

        self.assertEqual(set(existing["content"]), {"boot", "root"})
        self.assertEqual(existing["preserved_roles"], ["stub", "efi"])
        self.assertEqual(written["rewritten_roles"], ["boot", "root"])
        self.assertEqual(set(repaired["content"]), {"boot", "root"})
        self.assertEqual(repaired["preserved_roles"], ["stub", "efi"])
        self.assertEqual(self.content["disk0s3"], b"stub-old")
        self.assertEqual(self.content["disk0s4"], b"efi-old!")
        self.assertEqual(self.content["disk0s5"], b"boot-new")
        self.assertEqual(self.content["disk0s6"], b"root-new")
        self.assertEqual(self.disk_utility.resize_calls, [])
        self.assertEqual(self.disk_utility.add_calls, [])

    def test_readback_is_exhaustive_for_declared_writes_and_skips_preserved_content(self):
        self.adapter.validate_existing_install(self.plan)
        self.adapter.rewrite_existing_content(self.plan)
        self.content["disk0s4"][0] ^= 1

        self.assertEqual(
            json.loads(self.adapter.validate_repaired_content(self.plan))["preserved_roles"],
            ["stub", "efi"],
        )
        self.content["disk0s5"][0] ^= 1

        with self.assertRaisesRegex(
            AsahiAdapterError,
            "repair content changed",
        ):
            self.adapter.validate_repaired_content(self.plan)

    @staticmethod
    def _identity(content):
        return {
            "size_bytes": len(content),
            "sha256": "sha256:" + hashlib.sha256(content).hexdigest(),
        }

    def _open_partition(self, identifier, mode):
        self.opened_partitions.append((identifier, mode))
        return PartitionAccess(self.content[identifier], "w" in mode or "+" in mode)


_DEFAULT_CONTAINER = object()


class FakePart:
    def __init__(
        self,
        name,
        *,
        offset,
        size,
        free,
        part_type="Apple_APFS",
        uuid="11111111-1111-4111-8111-111111111111",
        container=_DEFAULT_CONTAINER,
    ):
        self.name = name
        self.offset = offset
        self.size = size
        self.free = free
        self.type = part_type
        self.uuid = uuid
        if container is _DEFAULT_CONTAINER:
            if not free and part_type == "Apple_APFS":
                ctnr_uuid = (
                    "22222222-2222-4222-8222-222222222222"
                    if uuid == "11111111-1111-4111-8111-111111111111"
                    else "33333333-3333-4333-8333-333333333333"
                )
                self.container = {
                    "APFSContainerUUID": ctnr_uuid,
                    "CapacityCeiling": size,
                }
            else:
                self.container = None
        else:
            self.container = container


class FakeDiskUtil:
    def __init__(self, partition_rounds):
        self.partition_rounds = list(partition_rounds)
        self.round = 0
        self.resize_calls = []
        self.add_calls = []
        self.mount_points = {}

    def get_info(self):
        return None

    def get_partitions(self, disk):
        index = min(self.round, len(self.partition_rounds) - 1)
        self.round += 1
        return self.partition_rounds[index]

    def get_resize_limits(self, name):
        index = max(0, min(self.round - 1, len(self.partition_rounds) - 1))
        for part in self.partition_rounds[index]:
            if part.name == name and not part.free:
                return {
                    "CurrentSize": part.size,
                    "ContainerCurrentSize": part.size,
                    "MinimumSizeNoGuard": 1,
                    "MinimumSizePreferred": 1,
                }
        return {}

    def resizeContainer(self, name, new_size):
        self.resize_calls.append((name, new_size))

    def addPartition(self, name, part_type, label, size):
        self.add_calls.append((name, part_type, label, size))
        source = self.partition_rounds[-1][0]
        return FakePart(
            "disk0s4",
            offset=source.offset,
            size=size,
            free=False,
        )

    def mount(self, name):
        return self.mount_points[name]


class PartitionAccess:
    def __init__(self, content, writable):
        self.content = content
        self.writable = writable
        self.stream = io.BytesIO(bytes(content))

    def __enter__(self):
        return self.stream

    def __exit__(self, exc_type, exc_value, traceback):
        if exc_type is None and self.writable:
            self.content[:] = self.stream.getvalue()
        self.stream.close()


class FakeInstaller:
    def __init__(self, dutil):
        self.dutil = dutil
        self.sys_disk = "disk0"
        # An M3 Air: asahi's own Stage 1 stays the boot object.
        self.sysinfo = SimpleNamespace(device_class="j613ap")
        self.ipsw = SimpleNamespace(version="14.8.3")
        self.osinfo = object()
        self.cur_os = "current-os"
        self.chosen_firmware = "unset"
        self.check_cur_os_calls = 0

    def choose_ipsw(self, supported_firmware):
        self.chosen_firmware = supported_firmware
        return self.ipsw

    def check_cur_os(self):
        self.check_cur_os_calls += 1


# A kmutil that prints each prompt before reading its answer, and echoes what
# a terminal would show: the confirmation and the user name, but never the
# password, which a real terminal reads with echo off.
PROMPTING_KMUTIL = """printf 'Are you sure you want to do this? (enter y or n) '; IFS= read -r a; echo "$a"
echo 'updating local machine policy...'; printf 'Username: '; IFS= read -r u; echo "$u"
printf 'Password: '; IFS= read -r p; echo
printf '%s|%s|%s' "$a" "$u" "$p" >"$PIPED"
[ "$a|$u|$p" = "y|scott|$EXPECTED_PASSWORD" ]"""

# Files step2.sh may leave in /tmp while it runs; none may outlive it.
STEP2_LOGS = ("bp.txt", "bless.log", "bputil.log", "bputil.status", "kmutil.log",
              "kmutil.status", "kmutil.pid", "kmutil.done")


class Step2ScriptTests(unittest.TestCase):
    """The Recovery setup: the installer's own name and one password prompt."""

    title = "Probe Installer"
    # How macOS and its recoveryOS run step2.sh's #!/bin/sh: bash in POSIX
    # mode. (Linux's /bin/sh is often dash, which the class below covers.)
    shell = [shutil.which("bash") or "/bin/bash", "--posix"]
    # The fake recoveryOS tools' interpreter.
    fake_shell = "/bin/sh"

    def make(self, owner, device_class="j314sap"):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        step2 = Path(root.name) / "step2.sh"
        step2.write_text("asahi step2")

        class Stub:
            def __init__(self, *args):
                self.osi = SimpleNamespace(vgid="0B1C2D3E-4F50-6172-8394-A5B6C7D8E9F0", preboot_vgid="1A2B3C4D-5E6F-7081-92A3-B4C5D6E7F809", recovery=root.name)
                self.sysinfo = SimpleNamespace(device_class=device_class)
                self.step2_sh = str(step2)

            def load_identity(self):
                pass

            def collect_firmware(self, pkg):
                pass

            def install_files(self, cur_os):
                # As the real stub does, with the plain image older firmware ships.
                image = Path(self.osi.recovery, self.osi.vgid, "usr/standalone/firmware/arm64eBaseSystem.dmg")
                image.parent.mkdir(parents=True, exist_ok=True)
                image.write_bytes(b"plain recovery image")

        with patch("omarchy_asahi.stub.StubInstaller", Stub), patch.dict(
            os.environ, {"OMARCHY_MACHINE_OWNER": owner, "OMARCHY_INSTALLER_NAME": self.title}
        ):
            installer = stub_installer("sysinfo", "dutil", "osinfo")
            installer.install_files("cur-os")
        return step2

    def test_the_setup_is_branded_and_asks_for_the_password_once(self):
        step2 = self.make("scott")
        text = step2.read_text()
        self.assertTrue(os.access(step2, os.X_OK))
        self.assertIn("${BOLD}Probe Installer${RST}", text)
        self.assertNotIn("MX Mac", text)
        self.assertEqual(re.findall(r"##[A-Z]+##", text), [])
        self.assertIn('VGID="0B1C2D3E-4F50-6172-8394-A5B6C7D8E9F0"', text)
        self.assertIn('PREBOOT="1A2B3C4D-5E6F-7081-92A3-B4C5D6E7F809"', text)
        self.assertIn('OWNER="scott"', text)
        # One prompt, kept whole: leading and trailing spaces are part of it.
        self.assertEqual(text.count("read -r PASSWORD"), 1)
        self.assertIn("IFS= read -r PASSWORD", text)
        self.assertIn('bputil -nc -v "$VGID" -u "$OWNER" -p "$PASSWORD"', text)
        # kmutil runs on a hidden terminal, recording its own process ID.
        self.assertIn('script -q -t 0 "$kmutil_log"', text)
        self.assertIn("echo $$ >/tmp/kmutil.pid; exec kmutil configure-boot -c boot.bin --raw --entry-point 2048", text)
        self.assertIn('run_with_spinner "$kmutil_status" 60 /tmp/kmutil.pid hidden_kmutil', text)
        self.assertEqual(text.count("Are you sure you want to do this? (y or n)"), 1)
        # The recoveryOS checks stay.
        self.assertIn("': Paired'", text)
        self.assertIn("'one true recoveryOS'", text)
        result = subprocess.run([*self.shell, "-n", str(step2)])
        self.assertEqual(result.returncode, 0)

    def test_only_neo_enables_and_discloses_custom_boot_arguments(self):
        neo = self.make("scott", device_class="j700ap").read_text()
        legacy = self.make("scott", device_class="j314sap").read_text()
        self.assertIn('bputil -nca -v "$VGID"', neo)
        self.assertIn('including USB proxy mode', neo)
        self.assertIn('bputil -nc -v "$VGID"', legacy)
        self.assertNotIn('bputil -nca', legacy)
        self.assertNotIn('including USB proxy mode', legacy)

    def step2_with_fakes(self, kmutil_body, paired=True, bputil_mode="ok", password="secret",
                         startup="macos"):
        """step2.sh in place, with fake recoveryOS tools first on PATH."""
        step2 = self.make("scott")
        root = Path(step2).parent
        resources = root / "Omarchy" / "Finish Installation.app" / "Contents" / "Resources"
        resources.mkdir(parents=True)
        script = resources / "step2.sh"
        script.write_text(step2.read_text())
        script.chmod(0o755)
        bin_dir = root / "bin"
        bin_dir.mkdir()
        sleep = shutil.which("sleep")
        fakes = {
            "bputil": "\n".join((
                f"[ \"$1\" = -d ] && echo 'OS Pairing Status: {'Paired' if paired else 'Not Paired'}'"
                " && echo 'OS Type: one true recoveryOS' && exit 0",
                'echo "$*" >>"$CALLS.bputil"',
                # Without -u, bputil asks the owner itself: the fallback.
                '[ "$4" = -u ] || exit 0',
                "echo 'It should only be used to understand how the security works.'",
                "echo 'Use at your own risk!'",
                '[ "$7" = "$EXPECTED_PASSWORD" ] || exit 1',
                f'[ "$BPUTIL_MODE" = hang ] && echo $$ >"$CALLS.bputil-pid" && exec {sleep} 30',
                '[ "$BPUTIL_MODE" = fail ] && exit 1',
                "exit 0",
            )),
            "stty": 'echo "$*" >>"$CALLS.stty"',
            "mount": "exit 0",
            "reboot": "exit 0",
            "shutdown": "exit 0",
            # script -q -t 0 log command...: the command's output goes to the
            # log, which is kept for the test because step2.sh deletes it. Like
            # the real script, which gives kmutil its own session on a hidden
            # terminal, Ctrl-C ends script but never reaches kmutil: here
            # kmutil runs in the background, where SIGINT is ignored. Its
            # answers come through descriptor 3, since dash replaces a
            # background job's stdin with /dev/null even after <&0.
            "script": "\n".join((
                'log=$4; shift 4',
                "trap 'exit 130' INT",
                'exec 3<&0',
                '"$@" <&3 3<&- >"$log" 2>&1 &',
                'wait $!; s=$?',
                'cp "$log" "$CALLS.kmutil-log"; exit $s',
            )),
            # Every sleep lasts 50 ms, so the one-minute deadline is twelve seconds.
            "sleep": f"exec {sleep} 0.05",
            # Like macOS's bless, it exits 0 whatever the password, and only
            # a right one changes the startup disk.
            "bless": "\n".join((
                '[ "$1" = --getBoot ] && { cat "$CALLS.boot"; exit 0; }',
                'echo "$*" >>"$CALLS.bless"',
                'case "$*" in',
                '*--stdinpass) IFS= read -r pw; echo "$pw" >>"$CALLS.bless"',
                '    [ "$pw" = "$EXPECTED_PASSWORD" ] && echo /dev/omarchy >"$CALLS.boot" ;;',
                # Without --stdinpass, bless asks the owner itself.
                '*) echo /dev/omarchy >"$CALLS.boot" ;;',
                'esac',
                "exit 0",
            )),
            "diskutil": "\n".join((
                '[ "$1" = info ] || exit 0',
                'case "$2" in',
                "/dev/omarchy|*/Omarchy) printf '   Device Node:  /dev/omarchy\\n   APFS Volume Group:  0B1C2D3E-4F50-6172-8394-A5B6C7D8E9F0\\n' ;;",
                "*) printf '   Device Node:  /dev/disk0s2\\n   APFS Volume Group:  MACOS-VG\\n' ;;",
                'esac',
            )),
            "kmutil": 'n=$(($(cat "$CALLS" 2>/dev/null || echo 0) + 1)); echo "$n" >"$CALLS"\n' + kmutil_body,
        }
        for name, body in fakes.items():
            (bin_dir / name).write_text(f"#!{self.fake_shell}\n" + body + "\n")
            (bin_dir / name).chmod(0o755)
        calls = root / "kmutil-calls"
        Path(f"{calls}.boot").write_text("/dev/omarchy\n" if startup == "omarchy" else "/dev/disk0s2\n")
        env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", CALLS=str(calls),
                   PIPED=str(root / "piped"), EXPECTED_PASSWORD=password, BPUTIL_MODE=bputil_mode)
        return script, env, calls

    def run_step2(self, kmutil_body, stdin="y\nsecret\n\n", **options):
        script, env, calls = self.step2_with_fakes(kmutil_body, **options)
        result = subprocess.run([*self.shell, str(script)], input=stdin, env=env,
                                capture_output=True, text=True, timeout=60)
        kmutil_calls = int(calls.read_text()) if calls.exists() else 0
        return result, kmutil_calls, calls

    def assert_nothing_left_in_tmp(self):
        for name in STEP2_LOGS:
            self.assertFalse(os.path.exists(f"/tmp/{name}"), name)

    def test_kmutil_is_answered_out_of_sight(self):
        result, kmutil_calls, calls = self.run_step2(PROMPTING_KMUTIL)
        out = result.stdout
        self.assertEqual(result.returncode, 0, out + result.stderr)
        self.assertEqual(kmutil_calls, 1)
        self.assertEqual(Path(calls.parent, "piped").read_text(), "y|scott|secret")
        self.assertNotIn("Username", out)
        self.assertNotIn("type y", out)
        self.assertEqual(out.count("Password for scott:"), 1)
        # Nothing changes before the owner agrees.
        self.assertLess(out.index("Are you sure you want to do this? (y or n)"), out.index("Password for scott:"))
        # The terminal shows what is typed, so the password goes only after
        # kmutil's own Password: prompt has turned echo off.
        log = Path(f"{calls}.kmutil-log").read_text()
        self.assertIn("scott", log)
        self.assertNotIn("secret", log)
        self.assert_nothing_left_in_tmp()

    def test_a_password_with_spaces_reaches_every_tool_intact(self):
        password = "  two words  "
        result, kmutil_calls, calls = self.run_step2(
            PROMPTING_KMUTIL, stdin=f"y\n{password}\n\n", password=password)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(kmutil_calls, 1)
        self.assertEqual(Path(calls.parent, "piped").read_text(), f"y|scott|{password}")

    def test_the_owner_can_decline_before_anything_changes(self):
        result, kmutil_calls, calls = self.run_step2("exit 0", stdin="n\n")
        self.assertEqual(result.returncode, 1)
        self.assertIn("Nothing was changed", result.stdout)
        self.assertNotIn("Password for", result.stdout)
        self.assertFalse(Path(f"{calls}.bputil").exists())
        self.assertEqual(kmutil_calls, 0)
        self.assert_nothing_left_in_tmp()

    def test_a_wrong_password_is_named_without_bputils_disclaimer(self):
        result, kmutil_calls, _ = self.run_step2(PROMPTING_KMUTIL, stdin="y\nwrong\nsecret\n\n")
        out = result.stdout
        self.assertEqual(result.returncode, 0, out + result.stderr)
        self.assertIn("That password didn't work for scott. Try again.", out)
        self.assertNotIn("Use at your own risk", out)
        # Each attempt says what it is doing while bputil works, and a
        # rejected one replaces that line with the reason.
        self.assertEqual(out.count("Updating Omarchy's security settings..."), 2)
        # (Text-mode capture turns the carriage return into a newline.)
        self.assertIn("\x1b[KThat password didn't work for scott.", out)
        self.assertEqual(kmutil_calls, 1)

    def test_bputil_lets_macos_ask_after_three_failures(self):
        result, _, calls = self.run_step2("exit 0", stdin="y\nw1\nw2\nw3\n\n", bputil_mode="fail")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("macOS asks itself now", result.stdout)
        attempts = Path(f"{calls}.bputil").read_text().splitlines()
        self.assertEqual(len(attempts), 4)
        self.assertEqual(attempts[-1], "-nc -v 0B1C2D3E-4F50-6172-8394-A5B6C7D8E9F0")

    def test_a_kmutil_that_fails_is_handed_to_the_owner(self):
        started = time.monotonic()
        result, kmutil_calls, _ = self.run_step2('[ "$n" -gt 1 ] && exit 0\necho "Username: Password:"; exit 1')
        out = result.stdout
        self.assertEqual(result.returncode, 0, out + result.stderr)
        self.assertEqual(kmutil_calls, 2)
        self.assertIn("Type y, then your user name and password", out)
        self.assertNotIn("Username:", out)
        # A failure is handed over at once, not after the one-minute deadline.
        self.assertLess(time.monotonic() - started, 8)

    def test_a_kmutil_that_stalls_is_stopped_before_the_owner_answers(self):
        # It keeps its own command line, as kmutil does, so it can be recognized.
        result, kmutil_calls, calls = self.run_step2(
            '[ "$n" -gt 1 ] && exit 0\necho $$ >"$CALLS.stalled"\nwhile :; do sleep 1; done')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(kmutil_calls, 2)
        self.assertIn("Type y, then your user name and password", result.stdout)
        # The stalled kmutil itself, not only script, is gone before the
        # second one starts.
        with self.assertRaises(ProcessLookupError):
            os.kill(int(Path(f"{calls}.stalled").read_text()), 0)

    def test_ctrl_c_stops_everything_it_started(self):
        import signal
        script, env, calls = self.step2_with_fakes("exit 0", bputil_mode="hang")
        process = subprocess.Popen([*self.shell, str(script)], env=env, stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                   start_new_session=True)
        process.stdin.write("y\nsecret\n")
        process.stdin.flush()
        hanging = Path(f"{calls}.bputil-pid")
        deadline = time.monotonic() + 20
        while not hanging.exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertTrue(hanging.exists(), "bputil never started")
        # Ctrl-C reaches the terminal's whole foreground process group.
        os.killpg(process.pid, signal.SIGINT)
        out, _ = process.communicate(timeout=20)
        self.assertEqual(process.returncode, 130)
        self.assertIn("Stopped.", out)
        time.sleep(0.5)
        with self.assertRaises(ProcessLookupError):
            os.killpg(process.pid, 0)
        self.assert_nothing_left_in_tmp()

    def test_a_rejected_password_never_reaches_kmutil(self):
        # After three rejected passwords bputil asks macOS itself; the third
        # rejected one must not then be typed into kmutil.
        started = time.monotonic()
        result, kmutil_calls, calls = self.run_step2("exit 0", stdin="y\nw1\nw2\nw3\n\n", bputil_mode="fail")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(kmutil_calls, 1)
        self.assertFalse(Path(f"{calls}.kmutil-log").exists(), "the hidden kmutil ran")
        self.assertIn("Type y, then your user name and password", result.stdout)
        self.assertLess(time.monotonic() - started, 8)

    def interrupt(self, kmutil_body, started_file, stdin, **options):
        """Run step2.sh, wait for `started_file`, then press Ctrl-C."""
        import signal
        script, env, calls = self.step2_with_fakes(kmutil_body, **options)
        process = subprocess.Popen([*self.shell, str(script)], env=env, stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                   start_new_session=True)
        process.stdin.write(stdin)
        process.stdin.flush()
        started = Path(f"{calls}.{started_file}")
        deadline = time.monotonic() + 20
        while not started.exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertTrue(started.exists(), f"{started_file} never appeared")
        os.killpg(process.pid, signal.SIGINT)
        out, _ = process.communicate(timeout=20)
        self.assertEqual(process.returncode, 130)
        self.assertIn("Stopped.", out)
        return calls

    def test_ctrl_c_at_the_password_prompt_restores_echo(self):
        # The fake stty's log appears when echo is turned off for the prompt.
        calls = self.interrupt("exit 0", "stty", stdin="y\n")
        self.assertEqual(Path(f"{calls}.stty").read_text().splitlines(), ["-echo", "echo"])
        self.assertFalse(Path(f"{calls}.bputil").exists())
        self.assert_nothing_left_in_tmp()

    def test_ctrl_c_during_the_hidden_kmutil_stops_it(self):
        # A kmutil that ignores Ctrl-C, as one on its own hidden terminal would.
        calls = self.interrupt(
            "trap '' INT\necho $$ >\"$CALLS.kmutil-pid\"\nwhile :; do sleep 1; done",
            "kmutil-pid", stdin="y\nsecret\n")
        with self.assertRaises(ProcessLookupError):
            os.kill(int(Path(f"{calls}.kmutil-pid").read_text()), 0)
        self.assert_nothing_left_in_tmp()

    def test_a_volume_group_that_is_not_a_uuid_is_refused(self):
        for vgid in ("", "VG-1", '0B1C2D3E-4F50-6172-8394-A5B6C7D8E9F0"; reboot; "'):
            root = tempfile.TemporaryDirectory()
            self.addCleanup(root.cleanup)
            step2 = Path(root.name) / "step2.sh"

            class Stub:
                def __init__(self, *args, vgid=vgid):
                    self.osi = SimpleNamespace(vgid=vgid, preboot_vgid="1A2B3C4D-5E6F-7081-92A3-B4C5D6E7F809",
                                               recovery=root.name)
                    self.step2_sh = str(step2)

                def load_identity(self):
                    pass

                def collect_firmware(self, pkg):
                    pass

                def install_files(self, cur_os):
                    image = Path(root.name, vgid, "usr/standalone/firmware/arm64eBaseSystem.dmg")
                    image.parent.mkdir(parents=True, exist_ok=True)
                    image.write_bytes(b"plain recovery image")

            with self.subTest(vgid=vgid), patch("omarchy_asahi.stub.StubInstaller", Stub), patch.dict(
                os.environ, {"OMARCHY_MACHINE_OWNER": "scott", "OMARCHY_INSTALLER_NAME": self.title}
            ), self.assertRaisesRegex(AsahiAdapterError, "volume group is invalid"):
                stub_installer("sysinfo", "dutil", "osinfo").install_files("cur-os")

    def test_an_unpaired_recovery_blesses_with_the_known_owner(self):
        result, kmutil_calls, calls = self.run_step2(PROMPTING_KMUTIL, stdin="secret\n\n", paired=False)
        self.assertEqual(result.returncode, 1)
        self.assertIn("Password for scott:", result.stdout)
        root = calls.parent
        self.assertEqual(
            Path(f"{calls}.bless").read_text().splitlines(),
            [f"--setBoot --mount {root / 'Omarchy'} --user scott --stdinpass", "secret"],
        )
        self.assertEqual(Path(f"{calls}.boot").read_text(), "/dev/omarchy\n")
        self.assertIn("choose Omarchy, and log in.", result.stdout)
        self.assertEqual(kmutil_calls, 0)

    def test_an_unpaired_recovery_checks_the_startup_disk_not_bless(self):
        # bless exits 0 after a wrong password, so only the startup disk tells.
        result, _, calls = self.run_step2("exit 0", stdin="wrong\nsecret\n\n", paired=False)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout.count("That password didn't work for scott. Try again."), 1)
        self.assertEqual(Path(f"{calls}.boot").read_text(), "/dev/omarchy\n")

    def test_an_unpaired_recovery_lets_bless_ask_after_three_failures(self):
        result, _, calls = self.run_step2("exit 0", stdin="a\nb\nc\n\n", paired=False)
        self.assertEqual(result.returncode, 1)
        self.assertIn("macOS asks itself now", result.stdout)
        self.assertEqual(Path(f"{calls}.bless").read_text().splitlines()[-1],
                         f"--setBoot --mount {calls.parent / 'Omarchy'}")
        self.assertEqual(Path(f"{calls}.boot").read_text(), "/dev/omarchy\n")

    def test_an_unpaired_recovery_already_starting_omarchy_asks_nothing(self):
        result, _, calls = self.run_step2("exit 0", stdin="\n", paired=False, startup="omarchy")
        self.assertEqual(result.returncode, 1)
        self.assertIn("is already the", result.stdout)
        self.assertNotIn("Password for", result.stdout)
        self.assertFalse(Path(f"{calls}.bless").exists())

    def test_every_line_fits_an_80_column_terminal(self):
        text = self.make("scott").read_text()
        for line in text.splitlines():
            match = re.match(r'\s*(?:echo|printf)\s+"(.*)"', line)
            if not match:
                continue
            shown = re.sub(r"\$\{(BOLD|RST)\}", "", match.group(1))
            shown = shown.replace("$os_name", "Omarchy").replace("\\n", "")
            self.assertLessEqual(len(shown), 76, shown)

    def test_an_unknown_owner_is_asked_for(self):
        text = self.make("").read_text()
        self.assertIn('OWNER=""', text)
        self.assertIn('if [ -z "$OWNER" ]', text)

    def test_a_title_that_could_break_the_script_is_refused(self):
        self.title = 'Probe"; reboot; "'
        with self.assertRaises(AsahiAdapterError):
            self.make("scott")

    def test_an_owner_that_could_break_the_script_is_refused(self):
        with self.assertRaises(AsahiAdapterError):
            self.make('scott"; rm -rf /; "')

    def test_the_template_has_only_its_four_placeholders(self):
        import re as _re
        self.assertEqual(
            set(_re.findall(r"##[A-Z]+##", STEP2_SCRIPT)),
            {"##TITLE##", "##VGID##", "##PREBOOT##", "##OWNER##"},
        )



@unittest.skipUnless(shutil.which("dash"), "dash is not installed")
class Step2ScriptDashTests(Step2ScriptTests):
    """The same under dash: step2.sh is #!/bin/sh, so it must stay POSIX."""

    shell = [shutil.which("dash") or "dash"]
    # Linux's /bin/sh is often dash, so the fakes run under it too.
    fake_shell = shutil.which("dash") or "dash"

class Macos26BootcachesTests(unittest.TestCase):
    class Stub:
        def __init__(self, *args, bless2):
            self.args = args
            self.bless2 = bless2

        def load_identity(self):
            self.bootcaches = {"bless2": dict(self.bless2)}
            return "identity"

        def collect_firmware(self, pkg):
            return pkg

        def install_files(self, cur_os):
            pass

    def make(self, bless2):
        with patch(
            "omarchy_asahi.stub.StubInstaller",
            lambda *args: self.Stub(*args, bless2=bless2),
        ):
            return stub_installer("sysinfo", "dutil", "osinfo")

    def test_macos_26_bootcaches_get_the_restore_bundle_every_macos_uses(self):
        # macOS 26.6 (25G72) bless2 names no RestoreBundlePath.
        installer = self.make({"Version": 1, "SupportsExternalPrebootObjects": True})
        self.assertEqual(installer.load_identity(), "identity")
        self.assertEqual(installer.bootcaches["bless2"]["RestoreBundlePath"], "./Restore")
        self.assertEqual(installer.args, ("sysinfo", "dutil", "osinfo"))

    def test_a_named_restore_bundle_is_kept(self):
        installer = self.make({"RestoreBundlePath": "./Elsewhere"})
        installer.load_identity()
        self.assertEqual(installer.bootcaches["bless2"]["RestoreBundlePath"], "./Elsewhere")


class FakeDecrypt:
    """omarchy_apple_aea.decrypt, writing each archive's known plaintext."""

    def __init__(self, plaintexts):
        self.plaintexts, self.calls = plaintexts, []

    def __call__(self, source, destination):
        self.calls.append(os.path.basename(source))
        if os.path.exists(destination):
            raise AssertionError(f"{destination} decrypted twice")
        name = os.path.basename(source)
        if name not in self.plaintexts:
            raise omarchy_apple_aea.AppleInputError(f"no key for {name}")
        Path(destination).write_bytes(self.plaintexts[name])


class EncryptedRecoveryFirmwareTests(unittest.TestCase):
    """macOS 26 recovery images are AEA archives hdiutil cannot attach."""

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        root = Path(self.temporary.name)
        self.work = root / "work"
        self.work.mkdir()
        self.recovery = root / "stub-recovery"
        self.image = self.recovery / "vgid-1/usr/standalone/firmware/arm64eBaseSystem.dmg"
        self.image.parent.mkdir(parents=True)
        previous = os.getcwd()
        os.chdir(self.work)
        self.addCleanup(os.chdir, previous)
        self.runs = []
        self.decrypt = FakeDecrypt({"arm64eBaseSystem.dmg": b"plain" + b"koly"})

    def make(self, image_bytes):
        self.image.write_bytes(image_bytes)
        test = self

        class Stub:
            def __init__(self, sysinfo, dutil, osinfo):
                self.sysinfo = SimpleNamespace(macos_build="27A5000")
                self.osi = SimpleNamespace(recovery=str(test.recovery), vgid="vgid-1")
                self.manifest = {"ProductBuildVersion": "25G83"}

            def load_identity(self):
                self.bootcaches = {"bless2": {}}

            def collect_firmware(self, pkg):
                fake_stub.subprocess.run(["hdiutil", "attach", "-quiet", "-readonly",
                                          "-mountpoint", "recovery", str(test.image)], check=True)
                if getattr(test, "failing", False):
                    raise OSError(1, "Operation not permitted")
                fake_stub.subprocess.run(["tar", "czf", "all_firmware.tar.gz"], check=True)
                fake_stub.subprocess.run(["hdiutil", "detach", "-quiet", "recovery"])
                return pkg

            def install_files(self, cur_os):
                pass

        def run(command, **kwargs):
            test.runs.append(command)
            return subprocess.CompletedProcess(command, 0)

        fake_stub = SimpleNamespace(
            StubInstaller=Stub,
            subprocess=SimpleNamespace(run=run, CompletedProcess=subprocess.CompletedProcess),
        )
        self.fake_stub = fake_stub
        with patch("omarchy_asahi.stub", fake_stub):
            installer = stub_installer("sysinfo", "dutil", "osinfo")
        return installer

    def collect(self, installer):
        with patch("omarchy_asahi.stub", self.fake_stub), patch(
            "omarchy_asahi.omarchy_apple_aea.decrypt", self.decrypt
        ):
            return installer.collect_firmware("pkg")

    def test_an_encrypted_image_is_attached_decrypted_on_any_running_macos(self):
        installer = self.make(b"AEA1" + b"\0" * 60)
        self.assertEqual(self.collect(installer), "pkg")
        decrypted = str((self.work / "decrypted-0-arm64eBaseSystem.dmg").resolve())
        self.assertEqual(Path(decrypted).read_bytes(), b"plainkoly")
        self.assertEqual(self.runs, [
            ["hdiutil", "attach", "-quiet", "-readonly", "-mountpoint", "recovery", decrypted],
            ["tar", "czf", "all_firmware.tar.gz"],
            ["hdiutil", "detach", "-quiet", "recovery"],
        ])
        # The stub's own image is untouched; install_files replaces it.
        self.assertEqual(self.image.read_bytes()[:4], b"AEA1")

    def test_a_failed_collection_detaches_the_recovery_ramdisk(self):
        # Run 1 on a J616s left its ramdisk attached, so run 2's attach failed.
        self.failing = True
        installer = self.make(b"koly" + b"\0" * 60)
        mountpoint = os.path.abspath("recovery")
        detaches = []
        with patch("omarchy_asahi.os.path.ismount", lambda path: path == mountpoint), \
                patch("omarchy_asahi.subprocess.run",
                      lambda command, **kwargs: detaches.append(command) or subprocess.CompletedProcess(command, 0)):
            with self.assertRaisesRegex(OSError, "Operation not permitted"):
                self.collect(installer)
        self.assertEqual(detaches, [["hdiutil", "detach", "-quiet", mountpoint]])

    def test_a_successful_collection_leaves_detaching_to_the_stub(self):
        installer = self.make(b"koly" + b"\0" * 60)
        detaches = []
        with patch("omarchy_asahi.os.path.ismount", lambda path: True), \
                patch("omarchy_asahi.subprocess.run",
                      lambda command, **kwargs: detaches.append(command) or subprocess.CompletedProcess(command, 0)):
            self.assertEqual(self.collect(installer), "pkg")
        self.assertEqual(detaches, [])

    def test_an_image_that_will_not_decrypt_is_refused(self):
        self.decrypt = FakeDecrypt({})
        installer = self.make(b"AEA1" + b"\0" * 60)
        with self.assertRaisesRegex(AsahiAdapterError, "could not decrypt arm64eBaseSystem.dmg"):
            self.collect(installer)
        self.assertEqual(self.runs, [])

    def test_a_plain_recovery_image_is_attached_as_before(self):
        installer = self.make(b"koly" + b"\0" * 60)
        self.collect(installer)
        self.assertEqual(self.decrypt.calls, [])
        self.assertEqual(self.runs[0][-1], str(self.image))
        self.assertEqual(self.runs[-1][:2], ["hdiutil", "detach"])


STUB_VG = "5A6B7C8D-9E0F-4A1B-8C2D-3E4F5A6B7C8D"


class DecryptedMacos26ImagesTests(unittest.TestCase):
    """The stub's recoveryOS cannot boot the AEA images in a macOS 26 restore image."""

    AEA = b"AEA1" + b"\0" * 60
    UDIF = b"plain image" + b"\0" * 600 + b"koly" + b"\0" * 508

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        root = Path(self.temporary.name)
        self.work = root / "work"
        self.work.mkdir()
        previous = os.getcwd()
        os.chdir(self.work)
        self.addCleanup(os.chdir, previous)
        self.stub_recovery = root / "stub-recovery"
        self.stub_preboot = root / "stub-preboot"
        self.stub_image = self.stub_recovery / STUB_VG / "usr/standalone/firmware/arm64eBaseSystem.dmg"
        self.stub_restore = self.stub_preboot / STUB_VG / "Restore"
        self.stub_image.parent.mkdir(parents=True)
        self.stub_restore.mkdir(parents=True)
        self.step2 = root / "step2.sh"
        self.cur_os = SimpleNamespace(recovery="/host-recovery", preboot="/host-preboot", vgid="host-vg")
        self.decrypt = FakeDecrypt({
            "arm64eBaseSystem.dmg": self.UDIF, "094-96734-093.dmg.aea": b"exclave plain",
        })

    def make(self, image, restore):
        self.stub_image.write_bytes(image)
        for name, data in restore.items():
            (self.stub_restore / name).write_bytes(data)
        test = self

        class Stub:
            def __init__(self, *args):
                self.sysinfo = SimpleNamespace(macos_build="27A5000")
                self.osi = SimpleNamespace(
                    recovery=str(test.stub_recovery), preboot=str(test.stub_preboot), vgid=STUB_VG,
                    preboot_vgid=STUB_VG,
                )
                self.step2_sh = str(test.step2)
                self.manifest = {"ProductBuildVersion": "25G83"}
                self.pb_vgid = str(test.stub_preboot / STUB_VG)
                self.bootcaches = {"bless2": {}}

            def load_identity(self):
                pass

            def collect_firmware(self, pkg):
                pass

            def install_files(self, cur_os):
                test.installed = cur_os

        with patch("omarchy_asahi.stub.StubInstaller", Stub):
            return stub_installer("sysinfo", "dutil", "osinfo")

    def install(self, installer):
        with patch("omarchy_asahi.omarchy_apple_aea.decrypt", self.decrypt):
            installer.install_files(self.cur_os)

    def test_encrypted_images_are_decrypted_in_place_on_any_running_macos(self):
        installer = self.make(self.AEA, {"094-96734-093.dmg.aea": self.AEA, "BuildManifest.plist": b"x"})
        self.install(installer)
        self.assertIs(self.installed, self.cur_os)
        self.assertEqual(self.stub_image.read_bytes(), self.UDIF)
        self.assertEqual((self.stub_restore / "094-96734-093.dmg.aea").read_bytes(), b"exclave plain")
        self.assertEqual((self.stub_restore / "BuildManifest.plist").read_bytes(), b"x")
        self.assertEqual(self.decrypt.calls, ["arm64eBaseSystem.dmg", "094-96734-093.dmg.aea"])
        # No decrypted copy is left behind in the working directory.
        self.assertEqual(list(self.work.iterdir()), [])
        # The same install also writes Omarchy's Recovery setup.
        self.assertIn(f'VGID="{STUB_VG}"', self.step2.read_text())

    def test_older_firmware_is_left_alone(self):
        installer = self.make(b"koly-free plain", {"094-1.dmg": b"plain"})
        self.install(installer)
        self.assertEqual(self.stub_image.read_bytes(), b"koly-free plain")
        self.assertEqual(self.decrypt.calls, [])

    def test_an_encrypted_file_that_will_not_decrypt_is_refused(self):
        installer = self.make(self.AEA, {"094-00000-000.dmg.aea": self.AEA})
        with self.assertRaisesRegex(AsahiAdapterError, "094-00000-000.dmg.aea"):
            self.install(installer)
        # Nothing in the stub is replaced until every image has decrypted.
        self.assertEqual(self.stub_image.read_bytes(), self.AEA)

    def test_a_recovery_image_that_does_not_decrypt_to_a_disk_image_is_refused(self):
        self.decrypt.plaintexts["arm64eBaseSystem.dmg"] = b"not a disk image" * 64
        installer = self.make(self.AEA, {})
        with self.assertRaisesRegex(AsahiAdapterError, "recovery image"):
            self.install(installer)
        self.assertEqual(self.stub_image.read_bytes(), self.AEA)


def j700_stage1(path=b"", window=0, uuid=b""):
    import struct as _struct
    import zlib as _zlib
    body = _struct.pack("<II40s192s", 1, window, uuid.ljust(40, b"\0"), path.ljust(192, b"\0"))
    block = b"AURORA-S1-CFG01\0" + body + _struct.pack("<I", _zlib.crc32(body))
    return b"m1n1 j700 stage 1" + block + b"\0" * 64 + b"STACKBOT"


class BoardStage1Tests(unittest.TestCase):
    UUID = "97c92d03-2cb3-461f-9134-134a58cc9fdc"

    def test_the_block_is_filled_in_place(self):
        import struct as _struct
        import zlib as _zlib
        image = j700_stage1()
        filled = fill_aurora_stage1(image, self.UUID, "m1n1/boot.bin", 5000)
        self.assertEqual(len(filled), len(image))
        self.assertTrue(filled.endswith(b"STACKBOT"))
        offset = filled.index(b"AURORA-S1-CFG01\0") + 16
        version, window, uuid, path = _struct.unpack_from("<II40s192s", filled, offset)
        self.assertEqual((version, window), (1, 5000))
        self.assertEqual(uuid.rstrip(b"\0"), self.UUID.encode())
        self.assertEqual(path.rstrip(b"\0"), b";m1n1/boot.bin")
        crc = _struct.unpack_from("<I", filled, offset + _struct.calcsize("<II40s192s"))[0]
        self.assertEqual(crc, _zlib.crc32(filled[offset:offset + _struct.calcsize("<II40s192s")]))

    def test_bad_inputs_are_refused(self):
        image = j700_stage1()
        for args in (
            (image, self.UUID.upper(), "m1n1/boot.bin", 0),
            (image, self.UUID, "/m1n1/boot.bin", 0),
            (image, self.UUID, "m1n1/../boot.bin", 0),
            (image, self.UUID, "m1n1/boot.bin", 100000),
            (image[:-8], self.UUID, "m1n1/boot.bin", 0),
            (image + image, self.UUID, "m1n1/boot.bin", 0),
        ):
            with self.assertRaises(AsahiAdapterError):
                fill_aurora_stage1(*args)

    def write_generic(self, root):
        target = Path(root) / "boot.bin"
        target.write_bytes(b"asahi stage 1")
        return target

    def test_a_neo_gets_the_filled_j700_stage1(self):
        with tempfile.TemporaryDirectory() as root:
            target = self.write_generic(root)
            package = {"esp/aurora/stage1-j700.bin": j700_stage1()}
            install_board_stage1("j700ap", "14.8.3", package.__getitem__, self.UUID.upper(), str(target))
            data = target.read_bytes()
            self.assertTrue(data.startswith(b"m1n1 j700 stage 1"))
            self.assertIn(b";m1n1/boot.bin", data)
            self.assertIn(self.UUID.encode(), data)

    def test_a_13_inch_m3_air_on_26_6_2_gets_the_filled_j613_stage1(self):
        import struct as _struct
        with tempfile.TemporaryDirectory() as root:
            target = self.write_generic(root)
            package = {"esp/aurora/stage1-j613.bin": j700_stage1(window=1234)}
            install_board_stage1("j613ap", "26.6.2", package.__getitem__, self.UUID, str(target))
            data = target.read_bytes()
            offset = data.index(b"AURORA-S1-CFG01\0") + 16
            _, window, uuid, path = _struct.unpack_from("<II40s192s", data, offset)
            self.assertEqual(window, 0)
            self.assertEqual(uuid.rstrip(b"\0"), self.UUID.encode())
            self.assertEqual(path.rstrip(b"\0"), b";m1n1/boot.bin")

    def test_other_macs_and_older_firmware_keep_the_asahi_stage1(self):
        package = {
            "esp/aurora/stage1-j613.bin": j700_stage1(),
            "esp/aurora/stage1-j700.bin": j700_stage1(),
        }
        for device_class, firmware in (
            ("j613ap", "14.8.3"),
            ("j613ap", "26.6"),
            ("j615ap", "26.6.2"),
            ("j413ap", "26.6.2"),
        ):
            with self.subTest(device_class=device_class, firmware=firmware), \
                    tempfile.TemporaryDirectory() as root:
                target = self.write_generic(root)
                install_board_stage1(device_class, firmware, package.__getitem__, self.UUID, str(target))
                self.assertEqual(target.read_bytes(), b"asahi stage 1")

    def test_a_26_6_2_air_image_without_the_j613_stage1_is_refused(self):
        for package in ({}, {"esp/aurora/stage1-j613.bin": b"not a stage 1"}):
            with self.subTest(package=package), tempfile.TemporaryDirectory() as root:
                target = self.write_generic(root)
                with self.assertRaises(AsahiAdapterError):
                    install_board_stage1("j613ap", "26.6.2", package.__getitem__, self.UUID, str(target))
                self.assertEqual(target.read_bytes(), b"asahi stage 1")

    def test_common_stage1_is_used_on_every_admitted_board_with_zero_delay(self):
        import struct as _struct
        package = {"esp/aurora/stage1.bin": j700_stage1(window=5000),
                   "esp/aurora/stage1-j700.bin": b"obsolete board image"}
        for board in ("j700ap", "j613ap", "j314sap", "j274ap"):
            with self.subTest(board=board), tempfile.TemporaryDirectory() as root:
                target = self.write_generic(root)
                install_board_stage1(board, "26.6.2", package.__getitem__, self.UUID, str(target), common_allowed=True)
                image = target.read_bytes()
                offset = image.index(b"AURORA-S1-CFG01\0") + 16
                self.assertEqual(_struct.unpack_from("<II", image, offset), (1, 0))
                self.assertIn(self.UUID.encode(), image)
                self.assertIn(b";m1n1/boot.bin", image)

    def test_unqualified_common_stage1_keeps_per_board_and_upstream_fallbacks(self):
        import struct
        package = {"esp/aurora/stage1.bin": b"unused common image",
                   "esp/aurora/stage1-j700.bin": j700_stage1(),
                   "esp/aurora/stage1-j613.bin": j700_stage1()}
        for board, firmware, expected in (
            ("j700ap", "26.6.2", b"AURORA-S1-CFG01"),
            ("j613ap", "26.6.2", b"AURORA-S1-CFG01"),
            ("j613ap", "14.8.3", b"asahi stage 1"),
            ("j314sap", "26.6.2", b"asahi stage 1"),
            ("j413ap", "26.6.2", b"asahi stage 1"),
        ):
            with self.subTest(board=board, firmware=firmware), tempfile.TemporaryDirectory() as root:
                target = self.write_generic(root)
                install_board_stage1(board, firmware, package.__getitem__, self.UUID, str(target))
                self.assertIn(expected, target.read_bytes())
                if board == "j700ap":
                    self.assertEqual(struct.unpack_from("<I", target.read_bytes(),
                                     target.read_bytes().index(b"AURORA-S1-CFG01") + 20)[0], 5000)

    def test_invalid_common_stage1_cannot_fall_back_to_legacy(self):
        for blob in (b"", b"malformed"):
            with tempfile.TemporaryDirectory() as root:
                target = self.write_generic(root)
                package = {"esp/aurora/stage1.bin": blob, "esp/aurora/stage1-j700.bin": j700_stage1()}
                with self.assertRaises(AsahiAdapterError):
                    install_board_stage1("j700ap", "26.6.2", package.__getitem__, self.UUID, str(target), common_allowed=True)
                self.assertEqual(target.read_bytes(), b"asahi stage 1")

    def test_a_neo_image_without_the_j700_stage1_is_refused(self):
        with tempfile.TemporaryDirectory() as root:
            target = self.write_generic(root)
            with self.assertRaisesRegex(AsahiAdapterError, "stage1-j700.bin"):
                install_board_stage1("j700ap", "14.8.3", {}.__getitem__, self.UUID, str(target))
            self.assertEqual(target.read_bytes(), b"asahi stage 1")


class MachOStage1Tests(unittest.TestCase):
    UUID = "97c92d03-2cb3-461f-9134-134a58cc9fdc"

    def test_the_block_inside_the_boot_object_is_filled_in_place(self):
        image = macho_stage1(j700_stage1())
        filled = fill_macho_stage1(image, self.UUID, "m1n1/boot-ctxr.bin")
        self.assertEqual(len(filled), len(image))
        raw = fill_aurora_stage1(j700_stage1(), self.UUID, "m1n1/boot-ctxr.bin", 0)
        self.assertEqual(filled, image.replace(j700_stage1(), raw))

    def test_a_raw_image_or_a_block_outside_text_exec_is_refused(self):
        outside = macho_stage1(b"no block here")
        outside = outside[:-len(j700_stage1())] + j700_stage1()
        for image in (j700_stage1(), outside):
            with self.assertRaises(AsahiAdapterError):
                fill_macho_stage1(image, self.UUID, "m1n1/boot-ctxr.bin")

    def test_the_choice_is_by_chip_not_board(self):
        members = {"esp/aurora/stage1.macho", "esp/m1n1/boot-ctxr.bin"}
        # A board no list names, on an M4-or-later chip, still gets it.
        self.assertEqual(confined_stage1("j999ap", 0x8132, members).stage2_member, "esp/m1n1/boot-ctxr.bin")
        self.assertEqual(confined_stage1("j775cap", 0x6050, members).member, "esp/aurora/stage1.macho")
        self.assertEqual(confined_stage1("j700ap", 0x8140, members).stage2_member, "esp/m1n1/boot-ctxr.bin")
        for device_class, chip_id in (("j713ap", 0x8122), ("j713ap", None), ("j613ap", 0x8122)):
            with self.subTest(device_class=device_class, chip_id=chip_id):
                self.assertIsNone(confined_stage1(device_class, chip_id, members))

    def test_only_an_image_without_the_macho_stage1_keeps_the_neo_raw(self):
        raw = {"esp/aurora/stage1-j700.bin", "esp/m1n1/boot-j700.bin"}
        macho = raw | {"esp/aurora/stage1.macho", "esp/m1n1/boot-ctxr.bin"}
        self.assertIsNone(confined_stage1("j700ap", 0x8140, raw))
        self.assertEqual(board_stage1("j700ap", "26.6.2", raw).member, "esp/aurora/stage1-j700.bin")
        self.assertIsNotNone(confined_stage1("j700ap", 0x8140, macho))
        self.assertIsNone(board_stage1("j700ap", "26.6.2", macho))
        # An M4 has no raw Stage 1 to keep.
        with self.assertRaisesRegex(AsahiAdapterError, "no esp/aurora/stage1.macho"):
            confined_stage1("j713ap", 0x8132, raw)
        # A Neo whose chip was not read never takes the raw Stage 1 beside a Mach-O one.
        with self.assertRaisesRegex(AsahiAdapterError, "execute window"):
            confined_stage1("j700ap", None, macho)
        self.assertIsNone(confined_stage1("j700ap", None, raw))


class EspBoardLayoutTests(unittest.TestCase):
    MEMBERS = [
        "esp/EFI/BOOT/BOOTAA64.EFI",
        "esp/aurora/stage1-j700.bin",
        "esp/m1n1/boot.bin",
        "esp/m1n1/boot-j700.bin",
    ]

    def test_common_image_uses_identical_layout_on_all_boards(self):
        members = ["esp/aurora/stage1.bin", "esp/m1n1/boot.bin", "esp/EFI/BOOT/BOOTAA64.EFI"]
        expected = {name: name[4:] for name in members}
        for board in ("j700ap", "j613ap", "j314sap", "j274ap"):
            with self.subTest(board=board):
                self.assertEqual(esp_board_layout(board, members, common_allowed=True), expected)
                # Leftovers from older image recipes must not override the
                # common Stage2 or be deployed alongside the common Stage1.
                self.assertEqual(esp_board_layout(board, members + self.MEMBERS, common_allowed=True), expected)

    def test_common_image_requires_common_stage2(self):
        with self.assertRaisesRegex(AsahiAdapterError, "common image has no esp/m1n1/boot.bin"):
            esp_board_layout("j700ap", ["esp/aurora/stage1.bin", "esp/m1n1/boot-j700.bin"], common_allowed=True)

    def test_a_neo_installs_its_stage2_as_m1n1_boot_bin(self):
        self.assertEqual(esp_board_layout("j700ap", self.MEMBERS), {
            "esp/EFI/BOOT/BOOTAA64.EFI": "EFI/BOOT/BOOTAA64.EFI",
            "esp/aurora/stage1-j700.bin": "aurora/stage1-j700.bin",
            "esp/m1n1/boot-j700.bin": "m1n1/boot.bin",
        })

    def test_other_macs_drop_the_neo_stage2(self):
        for device_class in ("j613ap", "j314s"):
            with self.subTest(device_class=device_class):
                self.assertEqual(esp_board_layout(device_class, self.MEMBERS), {
                    "esp/EFI/BOOT/BOOTAA64.EFI": "EFI/BOOT/BOOTAA64.EFI",
                    "esp/aurora/stage1-j700.bin": "aurora/stage1-j700.bin",
                    "esp/m1n1/boot.bin": "m1n1/boot.bin",
                })

    def test_a_payload_without_the_neo_stage2_is_unchanged_on_other_macs(self):
        members = ["esp/EFI/BOOT/BOOTAA64.EFI", "esp/m1n1/boot.bin"]
        for device_class in ("j613ap", "j314s"):
            with self.subTest(device_class=device_class):
                self.assertEqual(esp_board_layout(device_class, members), {
                    "esp/EFI/BOOT/BOOTAA64.EFI": "EFI/BOOT/BOOTAA64.EFI",
                    "esp/m1n1/boot.bin": "m1n1/boot.bin",
                })

    def test_a_neo_payload_without_its_stage2_is_refused(self):
        with self.assertRaisesRegex(AsahiAdapterError, "no esp/m1n1/boot-j700.bin for the MacBook Neo"):
            esp_board_layout("j700ap", ["esp/m1n1/boot.bin"])

    def test_an_image_with_the_macho_stage1_gives_the_neo_the_confined_layout(self):
        members = self.MEMBERS + ["esp/aurora/stage1.macho", "esp/m1n1/boot-ctxr.bin"]
        confined = ConfinedStage1("esp/aurora/stage1.macho", "esp/m1n1/boot-ctxr.bin")
        self.assertEqual(esp_board_layout("j700ap", members, confined=confined), {
            "esp/EFI/BOOT/BOOTAA64.EFI": "EFI/BOOT/BOOTAA64.EFI",
            "esp/aurora/stage1-j700.bin": "aurora/stage1-j700.bin",
            "esp/m1n1/boot.bin": "m1n1/boot.bin",
            "esp/m1n1/boot-ctxr.bin": "m1n1/boot-ctxr.bin",
        })
        # Without its raw pair too: an image need not carry it any more.
        self.assertEqual(esp_board_layout("j700ap", ["esp/m1n1/boot.bin"] + members[-2:], confined=confined), {
            "esp/m1n1/boot.bin": "m1n1/boot.bin",
            "esp/m1n1/boot-ctxr.bin": "m1n1/boot-ctxr.bin",
        })
        for device_class in ("j613ap", "j314s"):
            with self.subTest(device_class=device_class):
                self.assertEqual(esp_board_layout(device_class, members), {
                    "esp/EFI/BOOT/BOOTAA64.EFI": "EFI/BOOT/BOOTAA64.EFI",
                    "esp/aurora/stage1-j700.bin": "aurora/stage1-j700.bin",
                    "esp/m1n1/boot.bin": "m1n1/boot.bin",
                })

    def test_a_member_outside_the_esp_is_refused(self):
        with self.assertRaises(AsahiAdapterError):
            esp_board_layout("j613ap", ["root.img"])

    def copied_esp(self, root):
        for member in self.MEMBERS:
            path = Path(root, *member.split("/")[1:])
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(member.encode())

    def files(self, root):
        return {
            str(path.relative_to(root)): path.read_bytes()
            for path in Path(root).rglob("*") if path.is_file()
        }

    def test_the_copied_esp_becomes_the_neo_layout(self):
        with tempfile.TemporaryDirectory() as root:
            self.copied_esp(root)
            install_esp_board_layout("j700ap", self.MEMBERS, root)
            self.assertEqual(self.files(root), {
                "EFI/BOOT/BOOTAA64.EFI": b"esp/EFI/BOOT/BOOTAA64.EFI",
                "aurora/stage1-j700.bin": b"esp/aurora/stage1-j700.bin",
                "m1n1/boot.bin": b"esp/m1n1/boot-j700.bin",
            })

    def test_the_copied_esp_loses_the_neo_stage2_elsewhere(self):
        with tempfile.TemporaryDirectory() as root:
            self.copied_esp(root)
            install_esp_board_layout("j314s", self.MEMBERS, root)
            self.assertEqual(self.files(root), {
                "EFI/BOOT/BOOTAA64.EFI": b"esp/EFI/BOOT/BOOTAA64.EFI",
                "aurora/stage1-j700.bin": b"esp/aurora/stage1-j700.bin",
                "m1n1/boot.bin": b"esp/m1n1/boot.bin",
            })


class NewerTrackpadKeyTests(unittest.TestCase):
    """J700's Multitouch.im4p keys its trackpad C1FE, not C1FD."""

    def test_c1fe_counts_as_a_trackpad_while_firmware_is_collected(self):
        original = lambda key: "trackpad" if key.startswith("C1FD") else "unknown"
        multitouch = SimpleNamespace(device_key_to_kind=original, DEVICE_KIND_TRACKPAD="trackpad")
        seen = {}

        class Stub:
            def __init__(self, *args):
                pass

            def load_identity(self):
                pass

            def install_files(self, cur_os):
                pass

            def collect_firmware(self, pkg):
                seen["C1FE0,0"] = multitouch.device_key_to_kind("C1FE0,0")
                seen["C1FD0,0"] = multitouch.device_key_to_kind("C1FD0,0")
                seen["C1FB0,0"] = multitouch.device_key_to_kind("C1FB0,0")

        with patch("omarchy_asahi.stub.StubInstaller", Stub), patch(
            "omarchy_asahi.asahi_firmware", SimpleNamespace(multitouch=multitouch)
        ), patch("omarchy_asahi._is_encrypted", lambda path: False), patch(
            "omarchy_asahi.os.path.join", lambda *parts: "/".join(str(p) for p in parts)
        ):
            installer = stub_installer("sysinfo", "dutil", "osinfo")
            installer.osi = SimpleNamespace(recovery="r", vgid="v")
            installer.collect_firmware("pkg")
        self.assertEqual(seen, {"C1FE0,0": "trackpad", "C1FD0,0": "trackpad", "C1FB0,0": "unknown"})
        self.assertIs(multitouch.device_key_to_kind, original)


class NeoPeripheralCollectionTests(unittest.TestCase):
    def setUp(self):
        self.installer = SimpleNamespace(sysinfo=SimpleNamespace(device_class="j700ap"))
        self.original_als, self.original_isp = object(), object()
        self.commands = []
        self.process = SimpleNamespace(run=lambda command, **kwargs: self.commands.append(command))
        self.stub = SimpleNamespace(AlsFWCollection=self.original_als, ISPFWCollection=self.original_isp,
                                    subprocess=self.process)
        self.firmware = SimpleNamespace(core=SimpleNamespace(FWFile=lambda name, data: (name, data)), isp=object())
        self.names = {"apple/isp_" + item + ".dat" for item in ("1921_01XX", "1922_02XX", "1925_03XX")}
        test = self
        class Collection:
            def __init__(self, path):
                self.path = path
            def files(self):
                return [(name, b"setfile") for name in test.names]
        self.collection = Collection
        self.stack = __import__("contextlib").ExitStack()
        self.addCleanup(self.stack.close)
        self.stack.enter_context(patch("omarchy_asahi.stub", self.stub))
        self.stack.enter_context(patch("omarchy_asahi.asahi_firmware", self.firmware))
        self.stack.enter_context(patch("omarchy_asahi.omarchy_als.read_lsci", return_value=b"raw LSCI"))
        self.stack.enter_context(patch("omarchy_asahi.omarchy_als.calibration", return_value=b"v2 ALS"))
        self.stack.enter_context(patch("omarchy_asahi.omarchy_isp.collection_class", return_value=self.collection))

    def test_neo_collectors_and_raw_archive_restore_original_state(self):
        from omarchy_asahi import _neo_peripheral_collectors
        with tempfile.TemporaryDirectory() as work:
            old = os.getcwd()
            os.chdir(work)
            try:
                Path("recovery/usr/sbin").mkdir(parents=True)
                Path("recovery/usr/sbin/appleh16camerad").write_bytes(b"h16")
                with _neo_peripheral_collectors(self.installer):
                    self.assertEqual(self.stub.AlsFWCollection().files(), [
                        ("apple/j700-aop-als-cal.bin", ("apple/j700-aop-als-cal.bin", b"v2 ALS"))])
                    self.assertEqual({name for name, _ in self.stub.ISPFWCollection("recovery/usr/sbin").files()}, self.names)
                    self.stub.subprocess.run(["tar", "czf", "all_firmware.tar.gz", "old-input"])
                    command = self.commands[-1]
                    self.assertEqual(command[:4], ["tar", "czf", "all_firmware.tar.gz", "old-input"])
                    self.assertIn("appleh16camerad", command)
                    self.assertEqual(Path(command[-2], command[-1]).read_bytes(), b"raw LSCI")
                    self.stub.subprocess.run(["hdiutil", "attach", "recovery"])
                    self.assertEqual(self.commands[-1], ["hdiutil", "attach", "recovery"])
                self.assertIs(self.stub.AlsFWCollection, self.original_als)
                self.assertIs(self.stub.ISPFWCollection, self.original_isp)
                self.assertIs(self.stub.subprocess, self.process)
                self.assertFalse(Path(command[-2]).exists())
            finally:
                os.chdir(old)

    def test_missing_required_camera_setfile_stops_and_restores_hooks(self):
        from omarchy_asahi import _neo_peripheral_collectors
        self.names.remove("apple/isp_1925_03XX.dat")
        with self.assertRaisesRegex(AsahiAdapterError, "1925_03XX"):
            with _neo_peripheral_collectors(self.installer):
                self.stub.ISPFWCollection("recovery/usr/sbin")
        self.assertIs(self.stub.ISPFWCollection, self.original_isp)
        self.assertIs(self.stub.subprocess, self.process)

    def test_non_neo_never_reads_lsci_or_replaces_collectors(self):
        from omarchy_asahi import _neo_peripheral_collectors
        self.installer.sysinfo.device_class = "j314sap"
        with patch("omarchy_asahi.omarchy_als.read_lsci", side_effect=AssertionError("not Neo")):
            with _neo_peripheral_collectors(self.installer):
                self.assertIs(self.stub.AlsFWCollection, self.original_als)
                self.assertIs(self.stub.ISPFWCollection, self.original_isp)
                self.assertIs(self.stub.subprocess, self.process)

    def test_missing_als_stops_collection(self):
        from omarchy_asahi import _neo_peripheral_collectors
        with patch("omarchy_asahi.omarchy_als.read_lsci", side_effect=ValueError("no LSCI")):
            with self.assertRaisesRegex(AsahiAdapterError, "no LSCI"):
                with _neo_peripheral_collectors(self.installer):
                    self.fail("continued without ALS")

    def test_final_manifest_requires_trackpad_and_preserves_hardlink_files(self):
        from omarchy_asahi import _validate_neo_firmware_package
        manifest = ["FILE " + name + " SHA256 dummy" for name in self.names]
        manifest.append("FILE apple/j700-aop-als-cal.bin SHA256 dummy")
        package = SimpleNamespace(manifest=manifest)
        with self.assertRaisesRegex(AsahiAdapterError, "tpmtfw-j700"):
            _validate_neo_firmware_package(package)
        manifest.append("LINK apple/tpmtfw-j700.bin other-trackpad.bin")
        _validate_neo_firmware_package(package)


class NeoRadioFirmwareTests(unittest.TestCase):
    """The MacBook Neo's MT7932 inputs join its vendor firmware package."""

    import omarchy_mt7932 as radio
    files = {
        "mediatek/mt7932/" + name: name.encode() for name in (
            radio.WIFI_PATCH, radio.WIFI_RAM, "ppr.bin", "oca2.bin", "wcal.bin", "config-original.bin"
        )
    }
    files.update({"mediatek/" + name: name.encode() for name in radio.BT_FIRMWARE})
    files.update({"mediatek/" + name: name.encode() for name in (
        radio.BT_PTX, "j700-mt7932-btcal.bin", "j700-mt7932-bdaddr.bin"
    )})
    policy = {
        "mediatek/mt7932/policy/world-XZ.bin": b"J7RP world",
        "mediatek/mt7932/policy/US.bin": b"J7RP US",
    }

    def run_hook(self, device_class, collect, required=True, policy=None):
        package = SimpleNamespace(added=[])
        package.add_file = lambda name, data: package.added.append((name, data))
        installer = SimpleNamespace(sysinfo=SimpleNamespace(device_class=device_class))
        firmware = SimpleNamespace(core=SimpleNamespace(FWFile=lambda name, data: ("FWFile", name, data)))
        with patch("omarchy_asahi.asahi_firmware", firmware):
            _collect_neo_radios(installer, package, collect=collect, policy=policy or (lambda: self.policy),
                                required=required)
        return package.added

    def test_a_neo_adds_every_collected_file(self):
        added = self.run_hook("j700ap", lambda: self.files)
        everything = {**self.files, **self.policy}
        self.assertEqual(added, [
            (name, ("FWFile", name, data)) for name, data in sorted(everything.items())
        ])

    def test_a_failed_policy_keeps_bluetooth_and_the_other_radio_files(self):
        def broken():
            raise self.radio.Mt7932Error("the Wi-Fi country policy cannot be derived: version")

        def unexpected():
            raise KeyError("a parser fault nobody anticipated")

        for policy in (broken, unexpected, lambda: {},
                       lambda: {"mediatek/mt7932/policy/world-XZ.bin": b"J7RP"}):
            with self.subTest(policy=policy), self.assertLogs(level="WARNING") as logs:
                added = self.run_hook("j700ap", lambda: self.files, required=False, policy=policy)
            self.assertEqual(added, [
                (name, ("FWFile", name, data)) for name, data in sorted(self.files.items())
            ])
            self.assertIn("country policy unavailable", logs.output[0])

    def test_the_fetched_root_derives_the_policy_in_its_own_step(self):
        calls = []

        @contextmanager
        def root():
            yield "/fetched"

        def collect(path, policy=True):
            calls.append(("collect", path, policy))
            return self.files

        def country_policy(path):
            calls.append(("policy", path))
            raise self.radio.Mt7932Error("the Wi-Fi country policy cannot be derived: version")

        package = SimpleNamespace(added=[])
        package.add_file = lambda name, data: package.added.append(name)
        installer = SimpleNamespace(sysinfo=SimpleNamespace(device_class="j700ap"))
        firmware = SimpleNamespace(core=SimpleNamespace(FWFile=lambda name, data: data))
        with patch("omarchy_asahi.asahi_firmware", firmware), \
                patch("omarchy_asahi.omarchy_apple_aea.neo_radio_root", root), \
                patch("omarchy_asahi.omarchy_mt7932.collect", collect), \
                patch("omarchy_asahi.omarchy_mt7932.country_policy", country_policy):
            with self.assertLogs(level="WARNING"):
                _collect_neo_radios(installer, package, required=False)
            self.assertEqual(calls, [("collect", "/fetched", False), ("policy", "/fetched")])
            self.assertEqual(package.added, sorted(self.files))
            with self.assertRaisesRegex(AsahiAdapterError, "country policy"):
                _collect_neo_radios(installer, package, required=True)

    def test_required_radios_require_the_country_policy(self):
        def broken():
            raise self.radio.Mt7932Error("US.bin is not the pinned policy")

        with self.assertRaisesRegex(AsahiAdapterError, "not the pinned policy"):
            self.run_hook("j700ap", lambda: self.files, policy=broken)
        for missing in self.policy:
            partial = dict(self.policy)
            partial[missing] = b""
            with self.subTest(missing=missing), self.assertRaisesRegex(AsahiAdapterError, missing):
                self.run_hook("j700ap", lambda: self.files, policy=lambda: partial)

    def test_other_macs_collect_nothing(self):
        def collect():
            raise AssertionError("collected on a Mac that is not a Neo")
        self.assertEqual(self.run_hook("j613ap", collect), [])

    def test_a_failed_collection_stops_installation(self):
        import omarchy_mt7932

        def collect():
            raise omarchy_mt7932.Mt7932Error("the factory BWC2 record has no WCAL")
        with self.assertRaisesRegex(AsahiAdapterError, "no WCAL"):
            self.run_hook("j700ap", collect)

    def test_a_partial_or_empty_radio_package_is_rejected(self):
        for missing in self.files:
            partial = dict(self.files)
            partial[missing] = b""
            with self.subTest(missing=missing), self.assertRaisesRegex(AsahiAdapterError, "missing required"):
                self.run_hook("j700ap", lambda: partial)

    def test_optional_incomplete_radios_warn_without_aborting_installation(self):
        for files in ({}, {name: data for name, data in self.files.items()
                              if name != "mediatek/" + self.radio.BT_PTX}):
            with self.subTest(files=list(files)), self.assertLogs(level="WARNING") as logs:
                self.assertEqual(self.run_hook("j700ap", lambda: files, required=False), [])
            self.assertIn("radio firmware unavailable", logs.output[0])

    def test_optional_collector_failure_warns_without_aborting_installation(self):
        def collect():
            raise self.radio.Mt7932Error("factory calibration unavailable")

        with self.assertLogs(level="WARNING"):
            self.assertEqual(self.run_hook("j700ap", collect, required=False), [])

class NeoTouchIdCalibrationTests(unittest.TestCase):
    """The MacBook Neo's FSC2 calibration joins its vendor firmware package."""

    def run_hook(self, device_class, collect, partitions=None, sensor_present=lambda: True, required=True,
                 factory_root_key=None, collect_root_key=None):
        package = SimpleNamespace(added=[])
        package.add_file = lambda name, data: package.added.append((name, data))
        dutil = SimpleNamespace(
            find_system_disk=lambda: "disk0",
            disk_parts={"disk0": {"Partitions": partitions or [
                {"Content": "Apple_APFS_ISC", "DeviceIdentifier": "disk0s1"},
                {"Content": "Apple_APFS", "DeviceIdentifier": "disk0s2"},
            ]}},
        )
        installer = SimpleNamespace(sysinfo=SimpleNamespace(device_class=device_class), dutil=dutil)
        firmware = SimpleNamespace(core=SimpleNamespace(FWFile=lambda name, data: ("FWFile", name, data)))
        with patch("omarchy_asahi.asahi_firmware", firmware):
            if factory_root_key is None:
                import omarchy_mesa

                def factory_root_key():
                    raise omarchy_mesa.MesaError("no factory root key in this test")
            _collect_neo_touch_id(installer, package, collect=collect, sensor_present=sensor_present,
                                  factory_root_key=factory_root_key, required=required,
                                  collect_root_key=collect_root_key)
        return package.added

    def test_a_neo_reads_the_raw_iboot_system_container(self):
        devices = []

        def collect(device):
            devices.append(device)
            return {"apple/mesacal-j700.bin": b"img4"}

        self.assertEqual(self.run_hook("j700ap", collect), [
            ("apple/mesacal-j700.bin", ("FWFile", "apple/mesacal-j700.bin", b"img4")),
        ])
        self.assertEqual(devices, ["/dev/rdisk0s1"])

    def test_other_macs_collect_nothing(self):
        self.assertEqual(self.run_hook("j613ap", lambda device: self.fail("read the container")), [])

    def test_a_factory_root_key_is_collected_with_calibration(self):
        records = []

        def collect(device, root_key_record=None):
            records.append(root_key_record)
            files = {"apple/mesacal-j700.bin": b"img4"}
            if root_key_record is not None:
                files["apple/msrk-j700.bin"] = root_key_record
            return files

        self.run_hook("j700ap", collect, factory_root_key=lambda: self.fail("collected while disabled"))
        self.assertEqual(records, [None])
        records.clear()
        added = self.run_hook("j700ap", collect, factory_root_key=lambda: b"comb", collect_root_key=True)
        self.assertEqual(records, [b"comb"])
        self.assertEqual(added, [
            ("apple/mesacal-j700.bin", ("FWFile", "apple/mesacal-j700.bin", b"img4")),
            ("apple/msrk-j700.bin", ("FWFile", "apple/msrk-j700.bin", b"comb")),
        ])

    def test_a_failed_collection_stops_installation(self):
        import omarchy_mesa

        def collect(device):
            raise omarchy_mesa.MesaError("expected one signed FSC2 calibration, found 0")

        with self.assertRaisesRegex(AsahiAdapterError, "found 0"):
            self.run_hook("j700ap", collect)

    def test_unqualified_touch_id_does_not_block_os_installation(self):
        import omarchy_mesa
        def collect(device):
            raise omarchy_mesa.MesaError("no calibration")
        with self.assertLogs(level="WARNING"):
            self.assertEqual(self.run_hook("j700ap", collect, required=False), [])

    def test_no_builtin_sensor_skips_the_raw_container(self):
        self.assertEqual(self.run_hook("j700ap", lambda device: self.fail("read container"),
                                      sensor_present=lambda: False), [])

    def test_sensor_detection_error_is_not_treated_as_absence(self):
        def detect():
            raise OSError("ioreg failed")
        with self.assertRaisesRegex(AsahiAdapterError, "ioreg failed"):
            self.run_hook("j700ap", lambda device: self.fail("read container"), sensor_present=detect)

    def test_present_sensor_requires_nonempty_calibration(self):
        with self.assertRaisesRegex(AsahiAdapterError, "calibration is missing"):
            self.run_hook("j700ap", lambda device: {})

    def test_a_disk_without_its_container_first_is_not_read(self):
        partitions = [{"Content": "Apple_APFS", "DeviceIdentifier": "disk0s1"}]
        with self.assertRaisesRegex(AsahiAdapterError, "does not start"):
            self.run_hook("j700ap", lambda device: self.fail("read"), partitions)


class InstalledMacosWiFiTests(unittest.TestCase):
    """collect_firmware takes Wi-Fi through omarchy_wifi (aurora-installer 34f90a5)."""

    def collect(self, device_class, firmware, error=None):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        image = Path(root.name, "VG", "usr/standalone/firmware/arm64eBaseSystem.dmg")
        image.parent.mkdir(parents=True)
        image.write_bytes(b"plain recovery image")
        calls = []

        class Stub:
            def __init__(self, *args):
                self.osi = SimpleNamespace(vgid="VG", recovery=root.name)
                self.sysinfo = SimpleNamespace(device_class=device_class)

            def load_identity(self):
                pass

            def install_files(self, cur_os):
                pass

            def collect_firmware(self, pkg):
                calls.append(("collect", pkg))

        def require():
            calls.append(("require",))
            if error is not None:
                raise error

        @contextmanager
        def collectors(stub, upstream, machine, **kwargs):
            entry = ("collectors", stub is fake_stub, upstream, machine)
            if "read_board" in kwargs:
                entry += (kwargs["read_board"](),)
            calls.append(entry)
            yield SimpleNamespace(require=require)

        fake_stub = SimpleNamespace(StubInstaller=Stub, WiFiFWCollection=object, BluetoothFWCollection=object,
                                    subprocess=subprocess)
        with patch("omarchy_asahi.stub", fake_stub), patch("omarchy_asahi.asahi_firmware", firmware), \
                patch("omarchy_asahi.omarchy_wifi.collectors", collectors):
            stub_installer("sysinfo", "dutil", "osinfo").collect_firmware("pkg")
        return calls

    def test_collection_runs_inside_the_wifi_collectors_then_requires_radios(self):
        calls = self.collect("j614sap", SimpleNamespace(wifi="upstream wifi"))
        self.assertEqual(calls, [("collectors", True, "upstream wifi", "j614s"), ("collect", "pkg"), ("require",)])

    def test_a_package_without_radios_stops_the_install(self):
        import omarchy_wifi

        with self.assertRaisesRegex(AsahiAdapterError, "Wi-Fi firmware collection failed: j616s: lacks"):
            self.collect("j616sap", SimpleNamespace(wifi="upstream wifi"), omarchy_wifi.WiFiError("j616s: lacks"))

    def test_without_upstream_wifi_nothing_is_rebound(self):
        self.assertEqual(self.collect("j314sap", SimpleNamespace()), [("collect", "pkg")])

    def test_neo_keeps_wifi_collectors_without_broadcom_board_lookup(self):
        # J700's MediaTek MT7932 radios are collected by _collect_neo_radios,
        # while its ADT wlan node still carries wlan-pcie,bcm4387 beside
        # module-instance izuba. Keep omarchy_wifi.collectors active for
        # Recovery's dangling-alias handling, with read_board returning None.
        with patch("omarchy_asahi._neo_peripheral_collectors", return_value=contextmanager(lambda: (yield))()), \
                patch("omarchy_asahi._collect_neo_radios"), \
                patch("omarchy_asahi._collect_neo_touch_id"), \
                patch("omarchy_asahi._validate_neo_firmware_package"):
            calls = self.collect("j700ap", SimpleNamespace(wifi="upstream wifi"))
        self.assertEqual(
            calls,
            [("collectors", True, "upstream wifi", "j700", None), ("collect", "pkg"), ("require",)],
        )


class DiskUtilPartitionLookupHardeningTests(unittest.TestCase):
    def test_add_partition_retries_get_list_when_disk0_transiently_absent(self):
        import omarchy_asahi

        sleeps = []

        class TransientDiskUtil:
            def __init__(self):
                self.action_calls = 0
                self.list_calls = 0
                self.disk_parts = {"disk0": {"Partitions": [{"DeviceIdentifier": "disk0s2"}]}}

            def get_list(self):
                self.list_calls += 1
                # First two post-addPartition polls omit disk0 while macOS re-reads GPT.
                if self.list_calls <= 2:
                    self.disk_parts = {}
                else:
                    self.disk_parts = {
                        "disk0": {
                            "Partitions": [
                                {"DeviceIdentifier": "disk0s2"},
                                {"DeviceIdentifier": "disk0s4"},
                            ]
                        }
                    }

            def get_partitions(self, dskname):
                dsk = self.disk_parts[dskname]
                return [SimpleNamespace(name=p["DeviceIdentifier"]) for p in dsk["Partitions"]]

            def addPartition(self, after, fs, label, size):
                self.action_calls += 1
                disk = after.rsplit("s", 1)[0]
                self.get_list()
                parts = self.get_partitions(disk)
                for idx, part in enumerate(parts):
                    if part.name == after:
                        return parts[idx + 1]
                raise AssertionError("Could not find new partition")

        dutil = TransientDiskUtil()
        omarchy_asahi.harden_diskutil_partition_lookup(
            dutil,
            max_attempts=5,
            retry_delay=0.25,
            sleep=sleeps.append,
        )
        # Idempotent second call must not double-wrap.
        omarchy_asahi.harden_diskutil_partition_lookup(
            dutil,
            max_attempts=5,
            retry_delay=0.25,
            sleep=sleeps.append,
        )

        new_part = dutil.addPartition("disk0s2", "apfs", "Omarchy", 2_500_000_000)
        self.assertEqual(new_part.name, "disk0s4")
        self.assertEqual(dutil.action_calls, 1)
        self.assertEqual(dutil.list_calls, 3)
        self.assertEqual(sleeps, [0.25, 0.25])

    def test_get_partitions_fails_closed_after_retry_budget_exhausted(self):
        import omarchy_asahi

        sleeps = []

        class MissingDiskUtil:
            def __init__(self):
                self.list_calls = 0
                self.disk_parts = {}

            def get_list(self):
                self.list_calls += 1
                self.disk_parts = {}

            def get_partitions(self, dskname):
                return self.disk_parts[dskname]

        dutil = MissingDiskUtil()
        omarchy_asahi.harden_diskutil_partition_lookup(
            dutil,
            max_attempts=3,
            retry_delay=0.1,
            sleep=sleeps.append,
        )
        with self.assertRaises(KeyError):
            dutil.get_partitions("disk0")
        self.assertEqual(dutil.list_calls, 3)
        self.assertEqual(sleeps, [0.1, 0.1, 0.1])

    def test_refresh_parts_retries_get_info_when_sys_disk_transiently_absent(self):
        sleeps = []

        class FlakyInfoDiskUtil:
            def __init__(self):
                self.info_calls = 0
                self.disk_parts = {}
                self.disks = {}

            def get_info(self):
                self.info_calls += 1
                if self.info_calls < 3:
                    self.disk_parts = {}
                    self.disks = {}
                else:
                    self.disk_parts = {"disk0": {"Partitions": []}}
                    self.disks = {"disk0": {"Content": "GUID_partition_scheme"}}

            def get_list(self):
                self.get_info()

            def get_partitions(self, dskname):
                _ = self.disk_parts[dskname]
                return [SimpleNamespace(name="disk0s2")]

        dutil = FlakyInfoDiskUtil()
        installer = SimpleNamespace(dutil=dutil, sys_disk="disk0", parts=[])
        adapter = AsahiStage1Adapter(
            installer=installer,
            metadata_path="unused",
            payload_path="unused",
            stub_size=2_499_805_184,
            sleep=sleeps.append,
        )
        adapter._refresh_parts()
        self.assertEqual(dutil.info_calls, 3)
        self.assertEqual(len(sleeps), 2)
        self.assertEqual([p.name for p in installer.parts], ["disk0s2"])

    def test_refresh_parts_single_budget_and_fails_when_sys_disk_missing_from_disks(self):
        sleeps = []

        class MissingFromDisksDiskUtil:
            def __init__(self):
                self.info_calls = 0
                self.list_calls = 0
                self.disk_parts = {}
                self.disks = {}

            def get_info(self):
                self.info_calls += 1
                self.disk_parts = {"disk0": {"Partitions": []}}
                self.disks = {}

            def get_list(self):
                self.list_calls += 1

            def get_partitions(self, dskname):
                return [SimpleNamespace(name="disk0s2")]

        dutil = MissingFromDisksDiskUtil()
        installer = SimpleNamespace(dutil=dutil, sys_disk="disk0", parts=[])
        adapter = AsahiStage1Adapter(
            installer=installer,
            metadata_path="unused",
            payload_path="unused",
            stub_size=2_499_805_184,
            sleep=sleeps.append,
        )
        with self.assertRaises(KeyError):
            adapter._refresh_parts()
        self.assertEqual(dutil.info_calls, 11)
        self.assertEqual(dutil.list_calls, 0)
        self.assertEqual(len(sleeps), 10)

    def test_add_partition_never_selects_stale_free_extent_or_macos_partition(self):
        import omarchy_asahi

        sleeps = []

        class StaleListingDiskUtil:
            def __init__(self, reveal_on_poll):
                self.reveal_on_poll = reveal_on_poll
                self.action_calls = 0
                self.list_calls = 0
                self.disk_parts = {"disk0": {"Partitions": [{"DeviceIdentifier": "disk0s2"}]}}

            def action(self, *args, **kwargs):
                self.action_calls += 1

            def get_list(self):
                self.list_calls += 1
                if self.list_calls == 1:
                    # Poll 1: disk0 omitted completely
                    self.disk_parts = {}
                elif self.reveal_on_poll is not None and self.list_calls >= self.reveal_on_poll:
                    # Poll N: new stub disk0s4 finally visible
                    self.disk_parts = {
                        "disk0": {
                            "Partitions": [
                                {"DeviceIdentifier": "disk0s2"},
                                {"DeviceIdentifier": "disk0s4"},
                            ]
                        }
                    }
                else:
                    # Poll 2: disk0 present, but stale pre-mutation listing (disk0s4 missing)
                    self.disk_parts = {"disk0": {"Partitions": [{"DeviceIdentifier": "disk0s2"}]}}

            def get_partitions(self, dskname):
                entries = [p["DeviceIdentifier"] for p in self.disk_parts[dskname]["Partitions"]]
                parts = [SimpleNamespace(name="disk0s2", free=False, type="Apple_APFS")]
                if "disk0s4" in entries:
                    parts.append(
                        SimpleNamespace(
                            name="disk0s4",
                            free=False,
                            type="Apple_APFS",
                            offset=400_524_288_000,
                            size=2_499_805_184,
                            uuid="44444444-4444-4444-8444-444444444444",
                        )
                    )
                else:
                    # Upstream DiskUtil labels free space with the preceding partition name.
                    parts.append(SimpleNamespace(name="disk0s2", free=True, type=None))
                return parts

            def get_partition_info(self, dev, refresh_apfs=False):
                return SimpleNamespace(
                    name=dev,
                    free=False,
                    type="Apple_APFS",
                    offset=400_524_288_000 if dev == "disk0s4" else 524_288_000,
                    size=2_499_805_184 if dev == "disk0s4" else 400_000_000_000,
                    uuid=f"uuid-{dev}",
                )

            def addPartition(self, after, fs, label, size):
                raise AssertionError("wrapped addPartition should have replaced this")

        # 1. Stale poll 2 is skipped; poll 3 reveals disk0s4 with only 1 mutation call.
        dutil = StaleListingDiskUtil(reveal_on_poll=3)
        omarchy_asahi.harden_diskutil_partition_lookup(
            dutil, max_attempts=4, retry_delay=0.1, sleep=sleeps.append
        )
        part = dutil.addPartition("disk0s2", "apfs", "Omarchy", 2_499_805_184)
        self.assertEqual(part.name, "disk0s4")
        self.assertEqual(dutil.action_calls, 1)
        self.assertEqual(dutil.list_calls, 3)
        self.assertEqual(sleeps, [0.1, 0.1])

        # 2. If new partition never appears, fail closed and never return disk0s2.
        sleeps.clear()
        stuck = StaleListingDiskUtil(reveal_on_poll=None)
        omarchy_asahi.harden_diskutil_partition_lookup(
            stuck, max_attempts=3, retry_delay=0.1, sleep=sleeps.append
        )
        with self.assertRaisesRegex(AsahiAdapterError, "Could not find new partition"):
            stuck.addPartition("disk0s2", "apfs", "Omarchy", 2_499_805_184)
        self.assertEqual(stuck.action_calls, 1)
        self.assertEqual(stuck.list_calls, 4)
        self.assertEqual(sleeps, [0.1, 0.1, 0.1])

    def test_verify_prepared_target_refuses_macos_or_mismatched_partition(self):
        installer = SimpleNamespace(dutil=None, sys_disk="disk0", parts=[])
        adapter = AsahiStage1Adapter(
            installer=installer,
            metadata_path="unused",
            payload_path="unused",
            stub_size=2_499_805_184,
        )
        plan = SimpleNamespace(offset_bytes=400_524_288_000)
        macos_part = FakePart(
            "disk0s2",
            offset=524_288_000,
            size=400_000_000_000,
            free=False,
        )
        with self.assertRaisesRegex(AsahiAdapterError, "did not match the approved plan"):
            adapter._verify_prepared_target(macos_part, plan, previous_name="disk0s2")

        valid_stub = FakePart(
            "disk0s4",
            offset=400_524_288_000,
            size=2_499_805_184,
            free=False,
        )
        adapter._verify_prepared_target(valid_stub, plan, previous_name="disk0s2")

    def test_add_partition_rejects_missing_or_none_partitions_without_partition_disk(self):
        import omarchy_asahi

        class MalformedDiskUtil:
            def __init__(self, disk_entry):
                self.disk_parts = {"disk0": disk_entry}
                self.partition_disk_calls = 0
                self.action_calls = 0

            def get_list(self):
                pass

            def get_partitions(self, dskname):
                return []

            def get_partition_info(self, name, refresh_apfs=False):
                return None

            def action(self, *args, **kwargs):
                self.action_calls += 1

            def partitionDisk(self, *args, **kwargs):
                self.partition_disk_calls += 1
                return None

            def addPartition(self, after, fs, label, size):
                raise AssertionError("wrapped addPartition should have replaced this")

        missing_key = MalformedDiskUtil({})
        omarchy_asahi.harden_diskutil_partition_lookup(missing_key)
        with self.assertRaises(KeyError):
            missing_key.addPartition("disk0", "apfs", "Omarchy", 2_499_805_184)
        self.assertEqual(missing_key.partition_disk_calls, 0)
        self.assertEqual(missing_key.action_calls, 0)

        none_value = MalformedDiskUtil({"Partitions": None})
        omarchy_asahi.harden_diskutil_partition_lookup(none_value)
        with self.assertRaisesRegex(AsahiAdapterError, "invalid Partitions entry"):
            none_value.addPartition("disk0", "apfs", "Omarchy", 2_499_805_184)
        self.assertEqual(none_value.partition_disk_calls, 0)
        self.assertEqual(none_value.action_calls, 0)


if __name__ == "__main__":
    unittest.main()
