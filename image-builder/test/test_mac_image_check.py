#!/usr/bin/env python3
"""A build directory's payload, PROVENANCE and IMAGE must describe the same image and candidate set."""
import hashlib
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fixtures  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
MACHO_FIXTURE = fixtures.load("macho_fixture", "../Engine/overlay/tests/macho_fixture.py")
loader = importlib.machinery.SourceFileLoader("mac_image_check", str(ROOT / "bin/mac-image-check"))
spec = importlib.util.spec_from_loader("mac_image_check", loader)
check = importlib.util.module_from_spec(spec)
loader.exec_module(check)

NAME = "omarchy-2026.09.25-aarch64-apple-silicon-mac-edge-os-package.zip"
LAB = ["profile=lab", "lab_access_sha256=" + "d" * 64]
LAB_NAME = "omarchy-2026.09.25-aarch64-apple-silicon-mac-edge-lab-os-package.zip"
BUILT = "2026-09-25T03:04:05Z"
INPUTS = {
    "candidate_set": "apple-test-fixture",
    "candidate_source_commit": "a" * 40,
    "candidate_signer": "E" * 40,
    "candidate_receipt_sha256": "1" * 64,
    "candidate_manifest_sha256": "2" * 64,
    "omarchy_channel": "edge",
}
# A channel build's inputs (mac-image-inputs resolve --channel-set): the set is named for its database.
CHANNEL_DB = "7" * 64
CHANNEL_INPUTS = {
    "channel_set": f"omarchy-edge-{CHANNEL_DB[:12]}",
    "channel_signer": "40DFB630FF42BCFFB047046CF0134EE680CAC571",
    "channel_manifest_sha256": "8" * 64,
    "omarchy_channel": "edge",
    "omarchy_db_sha256": CHANNEL_DB,
}
# An rc build's inputs (resolve --channel rc --release-tag v4.5.0-rc2): the lane's set, tag and revision.
RC_INPUTS = dict(CHANNEL_INPUTS, channel_set=f"omarchy-rc-{CHANNEL_DB[:12]}", omarchy_channel="rc",
                 release_tag="v4.5.0-rc2", mac_revision="1")
RC_NAME = "omarchy-2026.09.25-aarch64-apple-silicon-mac-rc-os-package.zip"
CHANNEL_PACKAGES = [
    ("omarchy-dev", "4.0.0.r6971.g492b883-1", "omarchy-candidates", "omarchy-dev-4.0.0.r6971.g492b883-1-aarch64.pkg.tar.zst",
     "3" * 64),
    ("omarchy-mac", "0.1.4-1", "omarchy-candidates", "omarchy-mac-0.1.4-1-aarch64.pkg.tar.zst", "6" * 64),
    ("omarchy-keyring", "20251027-1", "omarchy", "omarchy-keyring-20251027-1-any.pkg.tar.zst", "9" * 64),
    ("glibc", "2.43-1", "core", "glibc-2.43-1-aarch64.pkg.tar.xz", "5" * 64),
]
PACKAGES = [
    ("omarchy", "4.0.0-1", "omarchy-candidates", "omarchy-4.0.0-1-aarch64.pkg.tar.xz", "3" * 64),
    ("uboot-aurora", "2026.07-1", "omarchy-candidates", "uboot-aurora-2026.07-1-aarch64.pkg.tar.zst", "4" * 64),
    ("glibc", "2.43-1", "core", "glibc-2.43-1-aarch64.pkg.tar.xz", "5" * 64),
]


def sha(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def package_set(packages) -> str:
    lines = sorted((f"{n}|{v}|{s}\n" for n, v, _, _, s in packages), key=str.encode)
    return hashlib.sha256("".join(lines).encode()).hexdigest()


def build(out: Path, packages=PACKAGES, candidates=PACKAGES[:2], inspection="passed", image_edit=None,
          profile=(), provenance_profile=None, name=None, inspection_digest=None, target_edit=None,
          sources=(("omarchy", "a" * 40),), runtime_sources=None, provenance_edit=None, legacy=False,
          inputs=INPUTS, pin=None, report_edit=None, recovery_app=None, builder_commit="c" * 40, grow=None,
          lane="edge", inputs_format="3") -> None:
    """A build directory as build-mac-image writes it; LEGACY, as a build before builds recorded their identity.
    With CHANNEL_INPUTS, a channel build: the image target names the channel set and database, INSPECTION the
    set it inspected, and PIN (the test image pin, empty for a public image) is recorded. BUILDER_COMMIT names
    the builder, and GROW (fixtures.write_payload) changes the payload's bytes, as a builder fix would."""
    lab = "profile=lab" in profile
    channel = "channel_set" in inputs
    name = name or (LAB_NAME if lab else NAME if lane == "edge" else RC_NAME)
    zip_path = out / name
    fixtures.write_payload(zip_path, check.BOOT_UUID, check.ROOT_UUID, recovery_app=recovery_app, grow=grow)
    (out / "installer_data.json").write_text(json.dumps(check.expected_metadata(name, recovery_app is not None)))
    if channel:
        target = {"channel_set": inputs["channel_set"], "channel_db_sha256": inputs["omarchy_db_sha256"]}
    else:
        target = {"candidate_set": inputs["candidate_set"], "candidate_source_commit": inputs["candidate_source_commit"]}
    target.update({"builder_commit": builder_commit, "builder_tree_clean": "true",
                   "image_profile": "lab" if lab else "release" if channel else "test",
                   "package_set_sha256": package_set(packages), "built": BUILT})
    if legacy:
        del target["package_set_sha256"], target["built"]
    if target_edit:
        target = target_edit(target)
    report = {"result": inspection, "runtime_sources": dict(sources) if runtime_sources is None else runtime_sources}
    if target is not None:
        report["image_target"] = target
    digest = inspection_digest or next((l.split("=", 1)[1] for l in profile if l.startswith("lab_access_sha256=")), None)
    if digest:
        report.update(profile="lab", lab_access_sha256=digest)
    if channel:
        report.update(set_kind="channel", set=inputs["channel_set"], database_sha256=inputs["omarchy_db_sha256"])
    if "release_tag" in inputs:
        tag, revision = inputs["release_tag"], inputs["mac_revision"]
        report["install_receipt"] = {
            "format": "1", "image": f"omarchy-mac-{tag[1:]}-r{revision}-2026.09.25-{package_set(packages)[:12]}",
            "release_tag": tag, "mac_revision": revision, "lane": lane, "catalog_channel": lane,
            "omarchy_mirror": lane, "omarchy_runtime_package": "omarchy", "omarchy_settings_package": "omarchy-settings",
            "omarchy_image_ref": tag, "package_set_sha256": package_set(packages), "built": BUILT}
    if report_edit:
        report_edit(report)
    (out / "INSPECTION").write_text(json.dumps(report))
    (out / "inputs").write_text(f"format={inputs_format}\n" + "".join(f"{k}={v}\n" for k, v in inputs.items()))
    lines = ["format=2", "kind=mac-image", f"lane={lane}", "kernel=linux-aurora", "platform=apple-silicon",
             "builder_commit=" + builder_commit, "builder_tree_clean=true", f"inputs_sha256={sha(out / 'inputs')}"]
    lines += [f"input.{k}={v}" for k, v in inputs.items()]
    lines += [f"candidate={n}|{v}|{f}|{s}" for n, v, _, f, s in candidates]
    lines += [f"candidate_source={n}|{c}" for n, c in sources]
    lines += ["hardware_setup=build", *([] if pin is None else [f"test_image_pin={pin}"]),
              *(profile if provenance_profile is None else provenance_profile),
              f"package_set_sha256={package_set(packages)}", *([] if legacy else [f"built={BUILT}"]),
              f"package_count={len(packages)}"]
    lines += [f"package={i}|{'|'.join(p)}" for i, p in enumerate(packages, 1)]
    lines += [f"installer_data_sha256={sha(out / 'installer_data.json')}", f"inspection_sha256={sha(out / 'INSPECTION')}",
              f"payload={name}|{zip_path.stat().st_size}|{sha(zip_path)}"]
    if provenance_edit:
        lines = provenance_edit(lines)
    (out / "PROVENANCE").write_text("\n".join(lines) + "\n")
    digests = check.check_payload(lane, zip_path, out / "installer_data.json", "lab" if name == LAB_NAME else "release")
    image = ["format=2", f"lane={lane}", "platform=apple-silicon", "builder_commit=" + builder_commit, "builder_tree_clean=true",
             # write_image's image_inputs: a format 2 record's asahi-alarm pins stay in inputs and PROVENANCE.
             *[f"{k}={v}" for k, v in inputs.items() if not k.startswith("asahi_alarm_")],
             "hardware_setup=build", *([] if pin is None else [f"test_image_pin={pin}"]), *profile,
             f"package_set_sha256={package_set(packages)}",
             *([] if legacy else [f"built={BUILT}"]),
             *[f"image_sha256={m}|{d}" for m, d in sorted(digests.items())], f"input_digest={sha(out / 'inputs')}"]
    if image_edit:
        image = image_edit(image)
    (out / "IMAGE").write_text("\n".join(image) + "\n")


class RuntimeProvidersTest(unittest.TestCase):
    """The names an image's packages fill under another name, from its set's import.json."""

    def providers(self, **summary):
        support = [{"name": n, "group": "support"} for n in ("aurora-audio", "alsa-ucm-conf-aurora", "speakerguardd",
                                                              "omarchy-aurora-firmware")]
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / "import.json").write_text(json.dumps(dict(summary, packages=summary["packages"] + support)))
            return check.runtime_providers(Path(directory))

    def test_an_edge_image_s_aura_fills_m1n1_aurora(self):
        edge = self.providers(boot_loader={"stage2": "aura", "stage1": "m1n1-aurora"},
                              packages=[{"name": "aura", "group": "boot"}, {"name": "m1n1-aurora", "group": "stage1"}])
        self.assertEqual(edge["m1n1-aurora"], "aura")
        rc = self.providers(boot_loader={"stage2": "m1n1-aurora", "stage1": "m1n1-aurora"},
                            packages=[{"name": "m1n1-aurora", "group": "boot"}])
        self.assertNotIn("m1n1-aurora", rc)
        with self.assertRaisesRegex(check.CheckError, "boot loader aura is not among its boot packages"):
            self.providers(boot_loader={"stage2": "aura", "stage1": "m1n1-aurora"},
                           packages=[{"name": "m1n1-aurora", "group": "stage1"}])


class ChannelBuildDirectoryTest(unittest.TestCase):
    """A channel build's records name the channel set and database, and describe a public image: one that
    carries the native Recovery app, which the installer finishes every public install with."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.out = Path(self.tmp.name) / "out"
        self.recovery = Path(self.tmp.name) / "recovery"
        self.inputs = dict(CHANNEL_INPUTS, recovery_app_manifest_sha256=fixtures.make_recovery_app(self.recovery))

    def tearDown(self):
        self.tmp.cleanup()

    def build(self, **options):
        if self.out.exists():
            shutil.rmtree(self.out)
        self.out.mkdir()
        settings = dict(packages=CHANNEL_PACKAGES, candidates=CHANNEL_PACKAGES[:2], inputs=self.inputs, pin="",
                        sources=(("omarchy-mac", "b" * 40),), recovery_app=self.recovery)
        build(self.out, **{**settings, **options})

    def test_an_older_build_with_a_format_2_record_still_checks(self):
        # Before omarchy-pkgs built asahi-alarm's packages, the record pinned asahi-alarm too.
        self.inputs.update(asahi_alarm_server="https://github.com/asahi-alarm/asahi-alarm/releases/download/aarch64",
                           asahi_alarm_db_sha256="2" * 64)
        self.build(inputs_format="2")
        check.check_provenance("edge", self.out)
        check.check_descriptor("edge", self.out)

    def test_a_channel_build_is_a_public_image_with_its_database_and_digests(self):
        self.build()
        check.check_provenance("edge", self.out)
        check.check_descriptor("edge", self.out)
        image = check.parse_fields(self.out / "IMAGE")
        self.assertEqual(image["omarchy_db_sha256"], [CHANNEL_DB])
        self.assertEqual(image["channel_set"], [CHANNEL_INPUTS["channel_set"]])
        self.assertNotIn("candidate_set", image)
        self.assertNotIn("profile", image)
        self.assertEqual(image["test_image_pin"], [""])
        provenance = check.parse_fields(self.out / "PROVENANCE")
        self.assertEqual(provenance["input.omarchy_db_sha256"], [CHANNEL_DB])
        self.assertEqual({p.split("|")[1]: p.split("|")[5] for p in provenance["package"]},
                         {n: s for n, _, _, _, s in CHANNEL_PACKAGES}, "PROVENANCE records every package's digest")

    def test_a_record_naming_a_retired_hardware_profile_is_refused(self):
        for target, edit in (("PROVENANCE", lambda lines: [*lines, "hardware_profile=neo"]),
                             ("IMAGE", lambda lines: [*lines, "hardware_profile=neo"])):
            with self.subTest(target):
                self.build(**{"provenance_edit" if target == "PROVENANCE" else "image_edit": edit})
                with self.assertRaisesRegex(check.CheckError, "retired hardware profile"):
                    getattr(check, "check_provenance" if target == "PROVENANCE" else "check_descriptor")("edge", self.out)

    def test_a_channel_build_carries_the_native_recovery_app(self):
        self.build()
        metadata = json.loads((self.out / "installer_data.json").read_text())
        self.assertEqual(metadata["os_list"][0]["recovery_gui"], "omarchy-native-v1")
        image = check.parse_fields(self.out / "IMAGE")
        self.assertEqual(image["recovery_app_manifest_sha256"], [self.inputs["recovery_app_manifest_sha256"]])
        members = {value.split("|", 1)[0] for value in image["image_sha256"]}
        for member in (check.recovery_app.PREFIX + check.recovery_app.MANIFEST,
                       check.recovery_app.PREFIX + check.recovery_app.APP + "/Contents/MacOS/OmarchyRecovery"):
            self.assertIn(member, members)

    def test_a_channel_build_without_the_native_recovery_app_is_refused(self):
        # The regression this guards: an edge image whose installs the app cannot hand to Recovery.
        self.build(inputs=CHANNEL_INPUTS, recovery_app=None)
        for mode, where in (("provenance", "PROVENANCE"), ("descriptor", "the inputs record")):
            with self.subTest(mode=mode), self.assertRaisesRegex(
                    check.CheckError, f"{where} pins no native Recovery app: a channel image must carry it"):
                getattr(check, f"check_{mode}")("edge", self.out)
        with self.assertRaisesRegex(check.CheckError, "pins no native Recovery app"):
            check.image_name("edge", self.out)
        result = subprocess.run([sys.executable, str(ROOT / "bin/mac-image-check"), "descriptor", "edge", str(self.out)],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn("pins no native Recovery app", result.stderr)

    def test_a_channel_build_must_carry_the_recovery_app_its_inputs_pin(self):
        # Pinned in the inputs, but the payload neither declares nor carries it.
        self.build(recovery_app=None)
        for mode in ("provenance", "descriptor"):
            with self.subTest(mode=mode), self.assertRaisesRegex(check.CheckError, "Recovery metadata does not match"):
                getattr(check, f"check_{mode}")("edge", self.out)

    def test_native_recovery_inventory_is_bound_to_image_inputs(self):
        recovery = Path(self.tmp.name) / "recovery"
        digest = fixtures.make_recovery_app(recovery)
        inputs = dict(CHANNEL_INPUTS, recovery_app_manifest_sha256=digest)
        self.build(inputs=inputs, recovery_app=recovery)
        check.check_provenance("edge", self.out)
        check.check_descriptor("edge", self.out)
        # A coherent output cannot silently substitute another recorded input.
        self.build(inputs=dict(inputs, recovery_app_manifest_sha256="0" * 64), recovery_app=recovery)
        for mode in ("provenance", "descriptor"):
            with self.subTest(mode=mode), self.assertRaisesRegex(check.CheckError, "pinned input"):
                getattr(check, f"check_{mode}")("edge", self.out)

    def test_descriptor_binds_the_recovery_input_to_actual_inputs_not_only_the_copy(self):
        recovery = Path(self.tmp.name) / "recovery"
        digest = fixtures.make_recovery_app(recovery)
        self.build(inputs=dict(CHANNEL_INPUTS, recovery_app_manifest_sha256=digest), recovery_app=recovery)
        inputs = self.out / "inputs"
        inputs.write_text(inputs.read_text().replace(f"recovery_app_manifest_sha256={digest}\n", ""))
        for filename, key in (("IMAGE", "input_digest"), ("PROVENANCE", "inputs_sha256")):
            path = self.out / filename
            path.write_text("\n".join(f"{key}={sha(inputs)}" if line.startswith(key + "=") else line
                                      for line in path.read_text().splitlines()) + "\n")
        with self.assertRaisesRegex(check.CheckError, "pinned inputs"):
            check.check_descriptor("edge", self.out)

    def test_a_channel_build_carries_no_test_image_pin(self):
        self.build(pin="omarchy omarchy-mac omarchy-settings")
        for mode in ("provenance", "descriptor"):
            with self.subTest(mode=mode), self.assertRaisesRegex(check.CheckError, "test image pin for a channel image"):
                getattr(check, f"check_{mode}")("edge", self.out)

    def test_a_channel_build_is_never_a_lab_image(self):
        self.build(profile=LAB)
        for mode in ("provenance", "descriptor"):
            with self.subTest(mode=mode), self.assertRaisesRegex(check.CheckError, "lab profile for a channel image"):
                getattr(check, f"check_{mode}")("edge", self.out)

    def test_the_image_target_and_inspection_must_name_the_channel_build(self):
        cases = {
            "the image target's channel_db_sha256 does not match": dict(
                target_edit=lambda t: dict(t, channel_db_sha256="0" * 64)),
            "the image target's profile does not match": dict(target_edit=lambda t: dict(t, image_profile="test")),
            "INSPECTION did not inspect the channel set": dict(
                report_edit=lambda r: r.update(database_sha256="0" * 64)),
        }
        for message, options in cases.items():
            with self.subTest(message=message):
                self.build(**options)
                with self.assertRaisesRegex(check.CheckError, message):
                    check.check_provenance("edge", self.out)

    def test_records_name_one_kind_of_set(self):
        mixed = dict(self.inputs, candidate_set="apple-test-fixture")
        self.build(inputs=mixed)
        for mode in ("provenance", "descriptor"):
            with self.subTest(mode=mode), self.assertRaisesRegex(check.CheckError, "names no single set"):
                getattr(check, f"check_{mode}")("edge", self.out)

    def test_the_payload_admits_every_board_and_carries_the_j700_boot_payloads(self):
        self.build()
        metadata = json.loads((self.out / "installer_data.json").read_text())
        target = metadata["os_list"][0]
        self.assertNotIn("allowed_device_classes", target)
        self.assertNotIn("excluded_device_classes", target)
        self.assertEqual(target["supported_fw"], ["13.5", "14.8.3", "26.5.1", "26.6.2", "27.2"])
        self.assertEqual(check.expected_metadata(RC_NAME)["os_list"][0]["supported_fw"],
                         ["13.5", "14.8.3", "26.5.1", "26.6.2"])
        self.assertEqual(
            check.expected_metadata("omarchy-2026.09.25-aarch64-apple-silicon-mac-stable-os-package.zip")["os_list"][0]["supported_fw"],
            ["13.5", "14.8.3", "26.5.1", "26.6.2"])
        for member in ("esp/aurora/stage1-j700.bin", "esp/m1n1/boot-j700.bin"):
            with self.subTest(member):
                fixtures.write_payload(self.out / NAME, check.BOOT_UUID, check.ROOT_UUID, omit=(member,),
                                       recovery_app=self.recovery)
                with self.assertRaisesRegex(check.CheckError, "missing members"):
                    check.check_payload("edge", self.out / NAME, self.out / "installer_data.json")

    @staticmethod
    def boot_object(subtype=0, **changes):
        """The engine tests' aura-shaped fileset boot object (Engine/overlay/tests/macho_fixture.py),
        with CPU subtype SUBTYPE."""
        data = bytearray(MACHO_FIXTURE.macho_stage1(fixtures.raw_stage1(), **changes))
        struct.pack_into("<I", data, 8, subtype)
        return bytes(data)

    @staticmethod
    def linker_macho():
        """aura edgeB2's packaged usr/share/aura/stage1/aura.macho: a fileset header, linker segments."""
        names = ("_HDR", "TEXT", "RODA", "DATA", "PYLD")
        commands = b"".join(MACHO_FIXTURE.segment(name, 0, 0, 0, 0) for name in names)
        header = struct.pack("<IIIIIIII", 0xFEEDFACF, 0x0100000C, 2, 12, len(names), len(commands), 0, 0)
        return header + commands + fixtures.raw_stage1()

    def confined_payload(self, **changes):
        extra = {"esp/aurora/stage1.macho": self.boot_object(),
                 "esp/m1n1/boot-ctxr.bin": b"m1n1" * 64}
        extra.update(changes)
        fixtures.write_payload(self.out / NAME, check.BOOT_UUID, check.ROOT_UUID, recovery_app=self.recovery,
                               extra={name: data for name, data in extra.items() if data is not None})

    def test_the_builders_macho_check_is_the_engines(self):
        # The build container mounts only image-builder/, so the check carries a copy.
        self.assertEqual((ROOT / "builder/omarchy_macho.py").read_bytes(),
                         (ROOT.parent / "Engine/overlay/src/omarchy_macho.py").read_bytes(),
                         "builder/omarchy_macho.py must stay a copy of the engine's")

    def test_a_payload_may_carry_the_m4_macho_stage1_and_confined_stage2(self):
        self.build()
        self.confined_payload()
        check.check_payload("edge", self.out / NAME, self.out / "installer_data.json")
        # aura writes CPU_SUBTYPE_ARM64E with kernel capability bits; a plain arm64 object passes too.
        for subtype in (0xC0000002, 0x2, 0):
            with self.subTest(subtype=hex(subtype)):
                self.confined_payload(**{"esp/aurora/stage1.macho": self.boot_object(subtype)})
                check.check_payload("edge", self.out / NAME, self.out / "installer_data.json")
        # An empty __TEXT_BOOT_EXEC gives kcbz 0, as the engine allows.
        self.confined_payload(**{"esp/aurora/stage1.macho": self.boot_object(
            extra_segments=(("__TEXT_BOOT_EXEC", 0),))})
        check.check_payload("edge", self.out / NAME, self.out / "installer_data.json")

    def test_the_m4_boot_payloads_are_refused_unless_matched_and_well_formed(self):
        self.build()
        cases = {
            "need esp/aurora/stage1.macho": {"esp/aurora/stage1.macho": None},
            "needs esp/m1n1/boot-ctxr.bin": {"esp/m1n1/boot-ctxr.bin": None},
            "not a 64-bit Arm Mach-O image": {"esp/aurora/stage1.macho": fixtures.raw_stage1()},
            "not a fileset boot object": {"esp/aurora/stage1.macho": self.boot_object(filetype=2)},
            "it has no __TEXT segment": {"esp/aurora/stage1.macho": self.linker_macho()},
            "16 MiB slot": {"esp/m1n1/boot-ctxr.bin": bytes((16 << 20) + 1)},
            "esp/m1n1/boot-ctxr-j713.bin is a per-board confined Stage 2": {"esp/m1n1/boot-ctxr-j713.bin": b"m1n1 j713"},
            "__TEXT_BOOT_EXEC, so iBoot would start SPTM": {"esp/aurora/stage1.macho": self.boot_object(
                extra_segments=(("__TEXT_BOOT_EXEC", 0x4000),))},
            "its entry point is outside __TEXT_EXEC": {"esp/aurora/stage1.macho": self.boot_object(
                entry_offset=0x10000)},
            "does not enter aura at its entry point": {"esp/aurora/stage1.macho": self.boot_object(
                entry_offset=0x804)},
            "does not start with aura": {"esp/aurora/stage1.macho": self.boot_object(load_header=None)},
            "duplicate segment __LINKEDIT": {"esp/aurora/stage1.macho": self.boot_object(
                extra_segments=(("__LINKEDIT", 0x4000),))},
            "is not file-backed at its virtual offset": {
                "esp/aurora/stage1.macho": self.boot_object()[:0x8000]},
        }
        for message, changes in cases.items():
            with self.subTest(message):
                self.confined_payload(**changes)
                with self.assertRaisesRegex(check.CheckError, message):
                    check.check_payload("edge", self.out / NAME, self.out / "installer_data.json")

    def test_the_payload_passes_the_engine_contract(self):
        self.build()
        metadata = json.loads((self.out / "installer_data.json").read_text())
        engine = json.loads((ROOT.parent / "Engine/installer_data.json").read_text())
        # A public edge image adds 27.2 and the native Recovery declaration to the engine's template.
        engine["os_list"][0].update(package=NAME, supported_fw=["13.5", "14.8.3", "26.5.1", "26.6.2", "27.2"],
                                    recovery_gui="omarchy-native-v1")
        self.assertEqual(metadata, engine)

    def test_a_public_image_is_named_for_its_lane_date_package_set_and_bytes(self):
        self.build()
        set_id, image_id = package_set(CHANNEL_PACKAGES)[:12], sha(self.out / NAME)[:12]
        expected = f"omarchy-mac-edge-2026.09.25-{set_id}-{image_id}"
        self.assertEqual(check.image_name("edge", self.out), expected)
        self.assertRegex(expected, check.IMAGE_NAME)
        result = subprocess.run([sys.executable, str(ROOT / "bin/mac-image-check"), "name", "edge", str(self.out)],
                                capture_output=True, text=True)
        self.assertEqual((result.returncode, result.stdout), (0, f"{expected}\n"))

    def test_a_builder_fix_on_the_same_packages_and_day_gets_its_own_name(self):
        # Run 39328508742: the same edge package set on the same UTC day as a published
        # release, rebuilt by a newer builder, was named like it and its upload refused.
        self.build()
        first = check.image_name("edge", self.out)
        self.build(builder_commit="d" * 40, grow={"esp/limine.conf": 1})
        second = check.image_name("edge", self.out)
        self.assertNotEqual(second, first)
        self.assertEqual(second.rsplit("-", 1)[0], first.rsplit("-", 1)[0], "the same lane, date and package set id")
        self.assertEqual(second.rsplit("-", 1)[1], sha(self.out / NAME)[:12])

    def test_the_same_bytes_keep_their_name(self):
        self.build()
        first = check.image_name("edge", self.out)
        copy = Path(self.tmp.name) / "copy"
        shutil.copytree(self.out, copy)
        self.assertEqual(check.image_name("edge", copy), first)
        self.assertEqual(check.image_name("edge", self.out), first)

    def test_the_name_pattern(self):
        for name, matches in (("omarchy-mac-edge-2026.10.19-71656b684cbe-0123456789ab", True),
                              ("omarchy-mac-stable-2026.10.19-71656b684cbe-0123456789ab", True),
                              ("omarchy-mac-edge-2026.10.19-71656b684cbe", False),
                              ("omarchy-mac-edge-2026.10.19-71656b684cbe-0123456789AB", False),
                              ("omarchy-mac-edge-2026.10.19-71656b684cbe-0123456789a", False),
                              ("omarchy-mac-beta-2026.10.19-71656b684cbe-0123456789ab", False)):
            with self.subTest(name):
                self.assertEqual(check.IMAGE_NAME.fullmatch(name) is not None, matches)

    def test_any_changed_package_changes_the_name(self):
        self.build()
        first = check.image_name("edge", self.out)
        changed = [*CHANNEL_PACKAGES[:3], ("glibc", "2.43-2", "core", "glibc-2.43-2-aarch64.pkg.tar.xz", "a" * 64)]
        self.build(packages=changed)
        self.assertNotEqual(check.image_name("edge", self.out), first)

    def test_only_a_public_image_is_named(self):
        cases = {
            "lab profile for a channel image": dict(profile=LAB),
            "test image pin for a channel image": dict(pin="omarchy omarchy-mac omarchy-settings"),
        }
        for message, options in cases.items():
            with self.subTest(message=message):
                self.build(**options)
                with self.assertRaisesRegex(check.CheckError, message):
                    check.image_name("edge", self.out)


class RcBuildDirectoryTest(unittest.TestCase):
    """An rc build's records carry its release tag and Mac revision, its image carries the install
    receipt that names them, and its name comes from the tag."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.out = Path(self.tmp.name) / "out"
        self.recovery = Path(self.tmp.name) / "recovery"
        self.inputs = dict(RC_INPUTS, recovery_app_manifest_sha256=fixtures.make_recovery_app(self.recovery))

    def tearDown(self):
        self.tmp.cleanup()

    def build(self, **options):
        if self.out.exists():
            shutil.rmtree(self.out)
        self.out.mkdir()
        settings = dict(packages=CHANNEL_PACKAGES, candidates=CHANNEL_PACKAGES[:2], inputs=self.inputs, pin="",
                        sources=(("omarchy-mac", "b" * 40),), recovery_app=self.recovery, lane="rc")
        build(self.out, **{**settings, **options})

    def refused(self, pattern, mode="descriptor", **options):
        self.build(**options)
        with self.assertRaisesRegex(check.CheckError, pattern):
            getattr(check, f"check_{mode}")("rc", self.out)

    def test_an_rc_build_passes_and_is_named_from_its_tag_and_revision(self):
        self.build()
        check.check_descriptor("rc", self.out)
        check.check_provenance("rc", self.out)
        expected = f"omarchy-mac-4.5.0-rc2-r1-2026.09.25-{package_set(CHANNEL_PACKAGES)[:12]}"
        self.assertEqual(check.image_name("rc", self.out), expected)
        self.assertRegex(expected, check.RELEASE_IMAGE_NAME)
        result = subprocess.run([sys.executable, str(ROOT / "bin/mac-image-check"), "name", "rc", str(self.out)],
                                capture_output=True, text=True)
        self.assertEqual((result.returncode, result.stdout), (0, f"{expected}\n"))

    def test_a_final_tag_is_named_apart_on_the_rc_lane(self):
        sha = "0123456789ab" + "0" * 52
        rc = check.release_image_name("rc", "v4.5.0", "1", "2026.11.04", sha)
        self.assertEqual(rc, "omarchy-mac-4.5.0-rc-r1-2026.11.04-0123456789ab")
        self.assertRegex(rc, check.RELEASE_IMAGE_NAME)
        self.assertEqual(check.release_image_name("stable", "v4.5.0", "1", "2026.11.04", sha),
                         "omarchy-mac-4.5.0-r1-2026.11.04-0123456789ab")

    def test_a_respin_takes_the_next_revision_and_keeps_its_bytes_out_of_the_name(self):
        self.inputs["mac_revision"] = "2"
        self.build(grow={"esp/limine.conf": 1})
        self.assertEqual(check.image_name("rc", self.out),
                         f"omarchy-mac-4.5.0-rc2-r2-2026.09.25-{package_set(CHANNEL_PACKAGES)[:12]}")

    def test_image_must_name_the_tag_and_revision_the_inputs_pin(self):
        self.refused("IMAGE does not name release_tag once",
                     image_edit=lambda lines: [l for l in lines if not l.startswith("release_tag=")])
        self.refused("IMAGE release_tag does not match the inputs record",
                     image_edit=lambda lines: [l.replace("v4.5.0-rc2", "v4.5.0-rc3") for l in lines])
        self.refused("IMAGE mac_revision does not match PROVENANCE",
                     provenance_edit=lambda lines: [l.replace("input.mac_revision=1", "input.mac_revision=2") for l in lines])

    def test_an_edge_image_names_no_release(self):
        out = Path(self.tmp.name) / "edge"
        out.mkdir()
        build(out, packages=CHANNEL_PACKAGES, candidates=CHANNEL_PACKAGES[:2], pin="", sources=(("omarchy-mac", "b" * 40),),
              recovery_app=self.recovery, inputs=dict(CHANNEL_INPUTS, recovery_app_manifest_sha256=self.inputs[
                  "recovery_app_manifest_sha256"]),
              image_edit=lambda lines: lines[:-1] + ["release_tag=v4.5.0-rc2", "mac_revision=1", lines[-1]])
        with self.assertRaisesRegex(check.CheckError, "an edge IMAGE names no release"):
            check.check_descriptor("edge", out)

    def test_the_receipt_must_name_this_build(self):
        def receipt(**changes):
            return lambda report: report["install_receipt"].update(changes)
        for changes, pattern in (({"release_tag": "v4.5.0-rc3"}, "the install receipt's release_tag does not match"),
                                 ({"mac_revision": "2"}, "the install receipt's mac_revision does not match"),
                                 ({"lane": "edge"}, "the install receipt's lane does not match"),
                                 ({"image": "omarchy-mac-4.5.0-rc2-r1-2026.09.26-" + "0" * 12},
                                  "the install receipt names the image omarchy-mac-4.5.0-rc2-r1-2026.09.26"),
                                 ({"package_set_sha256": "0" * 64},
                                  "the install receipt's package_set_sha256 does not match")):
            with self.subTest(changes=changes):
                self.refused(pattern, mode="provenance", report_edit=receipt(**changes))
        self.refused("INSPECTION records no install receipt", mode="provenance",
                     report_edit=lambda report: report.pop("install_receipt"))

    def test_an_edge_build_carries_no_receipt(self):
        out = Path(self.tmp.name) / "edge"
        out.mkdir()
        build(out, packages=CHANNEL_PACKAGES, candidates=CHANNEL_PACKAGES[:2], pin="", sources=(("omarchy-mac", "b" * 40),),
              recovery_app=self.recovery, inputs=dict(CHANNEL_INPUTS, recovery_app_manifest_sha256=self.inputs[
                  "recovery_app_manifest_sha256"]),
              report_edit=lambda report: report.update(install_receipt={"lane": "edge"}))
        with self.assertRaisesRegex(check.CheckError, "an edge image carries no install receipt"):
            check.check_provenance("edge", out)

    def test_the_release_name_pattern(self):
        for name, matches in (("omarchy-mac-4.5.0-rc2-r1-2026.10.28-71656b684cbe", True),
                              ("omarchy-mac-4.5.0-r3-2026.10.28-71656b684cbe", True),
                              ("omarchy-mac-4.5.0-rc2-r0-2026.10.28-71656b684cbe", False),
                              ("omarchy-mac-v4.5.0-rc2-r1-2026.10.28-71656b684cbe", False),
                              ("omarchy-mac-4.5.0-rc2-r1-2026.10.28-71656b684cbe-0123456789ab", False),
                              ("omarchy-mac-edge-2026.10.28-71656b684cbe-0123456789ab", False)):
            with self.subTest(name):
                self.assertEqual(check.RELEASE_IMAGE_NAME.fullmatch(name) is not None, matches)


class BuildDirectoryTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.out = Path(self.tmp.name) / "out"
        self.out.mkdir()

    def tearDown(self):
        self.tmp.cleanup()

    def test_a_consistent_build_directory_passes(self):
        build(self.out)
        check.check_provenance("edge", self.out)
        check.check_descriptor("edge", self.out)

    def test_a_candidate_set_image_is_not_named(self):
        build(self.out)
        with self.assertRaisesRegex(check.CheckError, "only a public image"):
            check.image_name("edge", self.out)

    def test_an_edge_stage1_source_is_recorded_and_never_installed(self):
        # An edge set's m1n1-aurora: carried for the Neo's raw Stage 1 beside the installed aura.
        source = "stage1_source=m1n1-aurora|1.6.1.aurora23-4|m1n1-aurora-1.6.1.aurora23-4-aarch64.pkg.tar.zst|" + "e" * 64
        build(self.out, provenance_edit=lambda lines: lines + [source])
        check.check_provenance("edge", self.out)
        installed = PACKAGES[0][0]
        for lines, message in (([source, source], "malformed Stage 1 source"),
                               ([source.rsplit("|", 1)[0] + "|bad"], "malformed Stage 1 source"),
                               ([source.replace("m1n1-aurora|", f"{installed}|", 1)],
                                f"installs {installed}, which the set carries only for its raw Stage 1")):
            with self.subTest(message=message):
                shutil.rmtree(self.out)
                self.out.mkdir()
                build(self.out, provenance_edit=lambda base, extra=lines: base + extra)
                with self.assertRaisesRegex(check.CheckError, message):
                    check.check_provenance("edge", self.out)

    def test_a_candidate_installed_from_another_repository(self):
        packages = [PACKAGES[0], ("uboot-aurora", "2026.07-1", "extra", PACKAGES[1][3], PACKAGES[1][4]), PACKAGES[2]]
        build(self.out, packages=packages)
        with self.assertRaisesRegex(check.CheckError, "uboot-aurora from the candidate set"):
            check.check_provenance("edge", self.out)

    def test_a_failed_inspection(self):
        build(self.out, inspection="failed")
        with self.assertRaisesRegex(check.CheckError, "INSPECTION did not pass"):
            check.check_provenance("edge", self.out)

    def test_image_names_another_candidate_set(self):
        build(self.out, image_edit=lambda lines: [l.replace("apple-test-fixture", "apple-test-other") for l in lines])
        with self.assertRaisesRegex(check.CheckError, "candidate_set"):
            check.check_descriptor("edge", self.out)

    def test_image_names_another_builder(self):
        build(self.out, image_edit=lambda lines: [("builder_commit=" + "d" * 40) if l.startswith("builder_commit")
                                                  else l for l in lines])
        with self.assertRaisesRegex(check.CheckError, "builder_commit"):
            check.check_descriptor("edge", self.out)

    def test_image_from_an_uncommitted_tree_says_so(self):
        build(self.out, image_edit=lambda lines: [l.replace("builder_tree_clean=true", "builder_tree_clean=false")
                                                  for l in lines])
        with self.assertRaisesRegex(check.CheckError, "builder_tree_clean"):
            check.check_descriptor("edge", self.out)

    def test_image_names_another_package_set(self):
        build(self.out, image_edit=lambda lines: [("package_set_sha256=" + "0" * 64) if l.startswith("package_set")
                                                  else l for l in lines])
        with self.assertRaisesRegex(check.CheckError, "package_set_sha256"):
            check.check_descriptor("edge", self.out)

    def test_image_and_provenance_record_one_build_time(self):
        def replace_built(value):
            return lambda lines: [f"built={value}" if l.startswith("built=") else l for l in lines]
        cases = (
            ("descriptor", dict(image_edit=replace_built("2026-09-25T03:04:06Z")), "IMAGE built does not match"),
            ("descriptor", dict(image_edit=lambda lines: [l for l in lines if not l.startswith("built=")]),
             "IMAGE built does not match PROVENANCE"),
            ("descriptor", dict(image_edit=lambda lines: lines + [f"built={BUILT}"]), "does not name built once"),
            ("descriptor", dict(image_edit=replace_built("2026-09-25 03:04:05")), "IMAGE names no UTC build time"),
            ("provenance", dict(provenance_edit=lambda lines: [l for l in lines if not l.startswith("built=")]),
             "records a build identity that PROVENANCE does not"),
            ("provenance", dict(provenance_edit=lambda lines: lines + [f"built={BUILT}"]), "does not name built once"),
            ("provenance", dict(provenance_edit=replace_built("2026-02-30T03:04:05Z")),
             "PROVENANCE names no UTC build time"),
        )
        for mode, options, message in cases:
            with self.subTest(message=message, mode=mode):
                shutil.rmtree(self.out)
                self.out.mkdir()
                build(self.out, **options)
                with self.assertRaisesRegex(check.CheckError, message):
                    getattr(check, f"check_{mode}")("edge", self.out)

    def test_a_build_from_before_builds_recorded_their_identity_passes(self):
        # Published images (preview-3-f22c43fb7903, the m1 and m2 lab kits) carry no
        # built= in IMAGE or PROVENANCE, and no identity in INSPECTION's image target.
        for profile in ((), LAB):
            with self.subTest(lab=bool(profile)):
                shutil.rmtree(self.out)
                self.out.mkdir()
                build(self.out, legacy=True, profile=profile)
                check.check_provenance("edge", self.out)
                check.check_descriptor("edge", self.out)

    def test_a_partial_build_identity_is_refused(self):
        without_built = lambda lines: [l for l in lines if not l.startswith("built=")]
        cases = (
            ("provenance", dict(legacy=True, target_edit=lambda t: {**t, "package_set_sha256": package_set(PACKAGES)}),
             "records a build identity that PROVENANCE does not"),
            ("provenance", dict(legacy=True, target_edit=lambda t: {**t, "built": BUILT}),
             "records a build identity that PROVENANCE does not"),
            ("provenance", dict(target_edit=lambda t: {k: v for k, v in t.items() if k != "package_set_sha256"}),
             "image target's package_set_sha256 does not match"),
            ("provenance", dict(legacy=True, provenance_edit=lambda lines: lines + [f"built={BUILT}"]),
             "image target's package_set_sha256 does not match"),
            ("descriptor", dict(legacy=True, image_edit=lambda lines: lines + [f"built={BUILT}"]),
             "IMAGE built does not match PROVENANCE"),
            ("descriptor", dict(image_edit=without_built), "IMAGE built does not match PROVENANCE"),
            ("descriptor", dict(provenance_edit=without_built), "IMAGE built does not match PROVENANCE"),
        )
        for mode, options, message in cases:
            with self.subTest(message=message, mode=mode, options=sorted(options)):
                shutil.rmtree(self.out)
                self.out.mkdir()
                build(self.out, **options)
                with self.assertRaisesRegex(check.CheckError, message):
                    getattr(check, f"check_{mode}")("edge", self.out)

    def test_inspection_must_read_this_builds_provenance_in_the_image(self):
        cases = {
            "does not record the image target": lambda t: None,
            "candidate_set does not match": lambda t: {**t, "candidate_set": "apple-test-other"},
            "candidate_source_commit does not match": lambda t: {**t, "candidate_source_commit": "b" * 40},
            "builder_commit does not match": lambda t: {**t, "builder_commit": "d" * 40},
            "builder_tree_clean does not match": lambda t: {**t, "builder_tree_clean": "false"},
            "profile does not match": lambda t: {**t, "image_profile": "lab"},
            "package_set_sha256 does not match": lambda t: {**t, "package_set_sha256": "0" * 64},
            "built does not match": lambda t: {**t, "built": "2026-09-25T03:04:06Z"},
            "image target's built does not match": lambda t: {k: v for k, v in t.items() if k != "built"},
        }
        for message, edit in cases.items():
            with self.subTest(message):
                shutil.rmtree(self.out)
                self.out.mkdir()
                build(self.out, target_edit=edit)
                with self.assertRaisesRegex(check.CheckError, message):
                    check.check_provenance("edge", self.out)

    def test_runtime_sources_must_be_inspections_and_the_sets(self):
        cases = {
            "no source": dict(sources=(), runtime_sources={}),
            "twice": dict(sources=(("omarchy", "a" * 40), ("omarchy", "a" * 40)), runtime_sources={"omarchy": "a" * 40}),
            "not a set package": dict(sources=(("omarchy", "a" * 40), ("glibc", "a" * 40))),
            "not a commit": dict(sources=(("omarchy", "a" * 39),)),
            "not inspection's": dict(runtime_sources={"omarchy": "a" * 40, "uboot-aurora": "b" * 40}),
            "another runtime commit": dict(sources=(("omarchy", "b" * 40),)),
        }
        for label, change in cases.items():
            with self.subTest(label):
                shutil.rmtree(self.out)
                self.out.mkdir()
                build(self.out, **change)
                with self.assertRaisesRegex(check.CheckError, "candidate source|runtime"):
                    check.check_provenance("edge", self.out)
        shutil.rmtree(self.out)
        self.out.mkdir()
        build(self.out, sources=(("omarchy", "a" * 40), ("uboot-aurora", "b" * 40)))
        check.check_provenance("edge", self.out)

    def test_a_changed_payload(self):
        build(self.out)
        with (self.out / NAME).open("ab") as stream:
            stream.write(b"\0")
        with self.assertRaises(check.CheckError):
            check.check_provenance("edge", self.out)

    def test_a_lab_image_on_edge_passes(self):
        build(self.out, profile=LAB)
        check.check_provenance("edge", self.out)
        check.check_descriptor("edge", self.out)

    def test_lab_and_release_payloads_are_told_apart_by_name(self):
        build(self.out, profile=LAB)
        with self.assertRaisesRegex(check.CheckError, "names a lab image"):
            check.check_payload("edge", self.out / LAB_NAME, self.out / "installer_data.json", "release")
        shutil.rmtree(self.out)
        self.out.mkdir()
        build(self.out)
        with self.assertRaisesRegex(check.CheckError, "does not name a lab image"):
            check.check_payload("edge", self.out / NAME, self.out / "installer_data.json", "lab")
        for mode in ("provenance", "descriptor"):
            with self.subTest(mode=mode):
                shutil.rmtree(self.out)
                self.out.mkdir()
                build(self.out, name=LAB_NAME)
                with self.assertRaisesRegex(check.CheckError, "names a lab image"):
                    getattr(check, f"check_{mode}")("edge", self.out)

    def test_inspection_must_carry_the_recorded_lab_digest(self):
        build(self.out, profile=LAB, inspection_digest="e" * 64)
        with self.assertRaisesRegex(check.CheckError, "INSPECTION's lab access digest"):
            check.check_provenance("edge", self.out)

    def test_a_lab_record_must_be_whole_and_agree(self):
        cases = {
            "names no lab access digest": dict(profile=["profile=lab"]),
            "not one profile=lab": dict(profile=["profile=release"]),
            "lab access on a release image": dict(profile=[LAB[1]]),
            "profile does not match PROVENANCE": dict(profile=LAB, provenance_profile=[]),
            "lab_access_sha256 does not match PROVENANCE": dict(
                profile=LAB, provenance_profile=["profile=lab", "lab_access_sha256=" + "e" * 64]),
        }
        for message, options in cases.items():
            with self.subTest(message=message):
                shutil.rmtree(self.out)
                self.out.mkdir()
                build(self.out, **options)
                with self.assertRaisesRegex(check.CheckError, message):
                    check.check_descriptor("edge", self.out)

    def test_a_lab_image_is_refused_on_release_lanes(self):
        for lane in ("rc", "stable"):
            with self.subTest(lane=lane):
                with self.assertRaisesRegex(check.CheckError, f"refused on the {lane} lane"):
                    check.check_recorded_profile(lane, {"profile": ["lab"], "lab_access_sha256": ["f" * 64]}, "IMAGE")
                with self.assertRaisesRegex(check.CheckError, f"refused on the {lane} lane"):
                    check.check_profile(lane, "lab")
                self.assertEqual(check.main(["mac-image-check", "tree", lane, str(self.out), "--candidates",
                                             str(self.out), "--profile", "lab"]), 1)
        self.assertEqual(check.main(["mac-image-check", "provenance", "edge", str(self.out), "--profile", "lab"]), 64)

    def test_payload_without_limine(self):
        build(self.out)
        payload = self.out / "unpacked"
        payload.mkdir()
        subprocess.run(["bsdtar", "-xf", str(self.out / NAME), "-C", str(payload)], check=True)
        (payload / "esp/EFI/BOOT/BOOTAA64.EFI").write_bytes(fixtures.payload_pe(b"GRUB 2.12\n"))
        (self.out / NAME).unlink()
        subprocess.run(["bsdtar", "--format", "zip", "-cf", str(self.out / NAME), "esp", "boot.img", "root.img",
                        "omarchy-volume.icns"], cwd=payload, check=True)
        with self.assertRaisesRegex(check.CheckError, "not Limine"):
            check.check_payload("edge", self.out / NAME, self.out / "installer_data.json")


class SubvolumeTest(unittest.TestCase):
    def test_the_five_subvolumes_and_snappers(self):
        self.assertFalse(check.check_subvolumes(["@", "@home", "@log", "@pkg", "@factory"]))
        self.assertFalse(check.check_subvolumes(["@", "@home", "@log", "@pkg", "@factory", "@/.snapshots"]))

    def test_optional_tmp_subvolume_and_coupling(self):
        self.assertTrue(check.check_subvolumes(["@", "@home", "@log", "@pkg", "@factory", "@tmp"]))
        self.assertTrue(check.check_subvolumes(["@", "@home", "@log", "@pkg", "@factory", "@tmp", "@/.snapshots"]))
        self.assertTrue(check.check_subvolumes(["@", "@home", "@log", "@pkg", "@factory", "@tmp"], expect_tmp=True))
        self.assertFalse(check.check_subvolumes(["@", "@home", "@log", "@pkg", "@factory"], expect_tmp=False))
        with self.assertRaisesRegex(check.CheckError, "subvolumes"):
            check.check_subvolumes(["@", "@home", "@log", "@pkg", "@factory"], expect_tmp=True)
        with self.assertRaisesRegex(check.CheckError, "subvolumes"):
            check.check_subvolumes(["@", "@home", "@log", "@pkg", "@factory", "@tmp"], expect_tmp=False)

    def test_a_missing_extra_or_other_nested_subvolume(self):
        for listed in (["@", "@home", "@log", "@factory"],
                       ["@", "@home", "@log", "@pkg", "@factory", "@swap"],
                       ["@", "@home", "@log", "@pkg", "@factory", "@tmp", "@swap"],
                       ["@", "@home", "@log", "@pkg", "@factory", "@/.snapshots", "@/.snapshots/1/snapshot"],
                       ["@", "@home", "@log", "@pkg", "@factory", "@factory/.snapshots"]):
            with self.subTest(listed), self.assertRaisesRegex(check.CheckError, "subvolumes"):
                check.check_subvolumes(listed)


class FstabTest(unittest.TestCase):
    """fstab accepts the base six lines (rc/stable) and optionally the exact /tmp subvol=/@tmp line (#24521)."""

    BASE = [
        f"UUID={check.ROOT_UUID}  /                      btrfs  noatime,compress=zstd,x-systemd.growfs,subvol=@       0 0",
        f"UUID={check.ROOT_UUID}  /home                  btrfs  noatime,compress=zstd,subvol=@home   0 0",
        f"UUID={check.ROOT_UUID}  /var/log               btrfs  noatime,compress=zstd,subvol=@log    0 0",
        f"UUID={check.ROOT_UUID}  /var/cache/pacman/pkg  btrfs  noatime,compress=zstd,subvol=@pkg    0 0",
        f"UUID={check.BOOT_UUID}  /boot                  ext4   defaults,noatime                     0 2",
        f"UUID={check.ESP_UUID}                             /boot/efi              vfat   umask=0077                           0 2",
    ]
    TMP = (
        f"UUID={check.ROOT_UUID}\t/tmp\tbtrfs\t"
        "compress=zstd,relatime,nosuid,nodev,subvol=/@tmp\t0\t0"
    )

    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        (self.root / "etc").mkdir()

    def write_fstab(self, lines: list[str]) -> None:
        (self.root / "etc/fstab").write_text("# /etc/fstab\n" + "\n".join(lines) + "\n")

    def test_without_tmp_line_passes(self):
        self.write_fstab(self.BASE)
        self.assertFalse(check.check_fstab(self.root))

    def test_with_exact_tmp_line_passes(self):
        self.write_fstab([*self.BASE, "# Temporary files on disk (omarchy-apply-tmp)", self.TMP])
        self.assertTrue(check.check_fstab(self.root))

    def test_wrong_tmp_subvolume_or_options_rejected(self):
        bad_lines = {
            "wrong subvolume": f"UUID={check.ROOT_UUID} /tmp btrfs compress=zstd,relatime,nosuid,nodev,subvol=/@temp 0 0",
            "root subvolume": f"UUID={check.ROOT_UUID} /tmp btrfs compress=zstd,relatime,nosuid,nodev,subvol=/@ 0 0",
            "missing leading slash": f"UUID={check.ROOT_UUID} /tmp btrfs compress=zstd,relatime,nosuid,nodev,subvol=@tmp 0 0",
            "wrong uuid": f"UUID={check.BOOT_UUID} /tmp btrfs compress=zstd,relatime,nosuid,nodev,subvol=/@tmp 0 0",
            "growfs kept": f"UUID={check.ROOT_UUID} /tmp btrfs compress=zstd,x-systemd.growfs,relatime,nosuid,nodev,subvol=/@tmp 0 0",
            "noatime kept": f"UUID={check.ROOT_UUID} /tmp btrfs noatime,compress=zstd,nosuid,nodev,subvol=/@tmp 0 0",
            "missing nosuid": f"UUID={check.ROOT_UUID} /tmp btrfs compress=zstd,relatime,nodev,subvol=/@tmp 0 0",
            "wrong fs_passno": f"UUID={check.ROOT_UUID} /tmp btrfs compress=zstd,relatime,nosuid,nodev,subvol=/@tmp 0 2",
        }
        for label, line in bad_lines.items():
            with self.subTest(label):
                self.write_fstab([*self.BASE, line])
                with self.assertRaisesRegex(check.CheckError, "fstab"):
                    check.check_fstab(self.root)

    def test_foreign_extra_line_rejected(self):
        foreign = {
            "extra mount": [*self.BASE, f"UUID={check.ROOT_UUID} /mnt/extra btrfs subvol=@extra 0 0"],
            "extra mount after tmp": [*self.BASE, self.TMP, "tmpfs /mnt/ram tmpfs defaults 0 0"],
            "duplicate tmp": [*self.BASE, self.TMP, self.TMP],
            "tmp in wrong order": [*self.BASE[:4], self.TMP, *self.BASE[4:]],
        }
        for label, lines in foreign.items():
            with self.subTest(label):
                self.write_fstab(lines)
                with self.assertRaisesRegex(check.CheckError, "fstab"):
                    check.check_fstab(self.root)


class TmpSubvolumeTest(unittest.TestCase):
    """@tmp in root.img must be an empty mode-1777 directory tagged user.omarchy.tmp=1."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.subvol = self.tmp / "@tmp"
        self.subvol.mkdir()
        self.subvol.chmod(0o1777)

    def test_valid_tagged_empty_tmp_subvolume(self):
        os.setxattr(self.subvol, "user.omarchy.tmp", b"1")
        check.check_tmp_subvolume(self.subvol)

    def test_untagged_wrong_tag_wrong_mode_nonempty_or_symlink_rejected(self):
        with self.assertRaisesRegex(check.CheckError, "user.omarchy.tmp"):
            check.check_tmp_subvolume(self.subvol)
        os.setxattr(self.subvol, "user.omarchy.tmp", b"0")
        with self.assertRaisesRegex(check.CheckError, "user.omarchy.tmp"):
            check.check_tmp_subvolume(self.subvol)
        os.setxattr(self.subvol, "user.omarchy.tmp", b"1")
        self.subvol.chmod(0o755)
        with self.assertRaisesRegex(check.CheckError, "1777"):
            check.check_tmp_subvolume(self.subvol)
        self.subvol.chmod(0o1777)
        (self.subvol / "leftover").write_text("x")
        with self.assertRaisesRegex(check.CheckError, "not empty"):
            check.check_tmp_subvolume(self.subvol)
        link = self.tmp / "@tmp-link"
        link.symlink_to(self.subvol)
        with self.assertRaisesRegex(check.CheckError, "not a directory"):
            check.check_tmp_subvolume(link)



class BootTreeTest(unittest.TestCase):
    """The installed /boot and ESP of a fresh image: Limine only, no GRUB."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        boot = self.root / "boot"
        for name in (f"vmlinuz-{check.KERNEL}", f"initramfs-{check.KERNEL}.img", "efi/EFI/BOOT/BOOTAA64.EFI",
                     "efi/m1n1/boot.bin", "efi/limine.conf", f"efi/EFI/Linux/omarchy_{check.KERNEL}.efi"):
            (boot / name).parent.mkdir(parents=True, exist_ok=True)
            (boot / name).write_bytes(b"x")
        (boot / "efi/omarchy").mkdir()
        (boot / "omarchy").mkdir()
        (self.root / "etc/default").mkdir(parents=True)
        (self.root / "etc/default/limine").write_text(
            f'ESP_PATH="/boot/efi"\nKERNEL_CMDLINE[default]="root=UUID={check.ROOT_UUID} rw '
            'rootflags=subvol=@,x-systemd.device-timeout=0 zswap.enabled=0 rootfstype=btrfs quiet splash"\n')

    def test_limine_only(self):
        check.check_boot(self.root)

    def test_grub_leftovers_fail(self):
        for name in ("boot/grub", "etc/default/update-grub"):
            with self.subTest(name=name):
                path = self.root / name
                path.mkdir() if name == "boot/grub" else path.write_text('TARGET="/boot/grub/grub-aa64.efi"\n')
                with self.assertRaisesRegex(check.CheckError, "without GRUB"):
                    check.check_boot(self.root)
                path.rmdir() if path.is_dir() else path.unlink()

    def test_command_line_without_the_root_fails(self):
        (self.root / "etc/default/limine").write_text('KERNEL_CMDLINE[default]="quiet splash"\n')
        with self.assertRaisesRegex(check.CheckError, "lacks root=UUID="):
            check.check_boot(self.root)

    def test_command_line_set_or_extended(self):
        line = (f"root=UUID={check.ROOT_UUID} rw rootflags=subvol=@,x-systemd.device-timeout=0 "
                "zswap.enabled=0 rootfstype=btrfs quiet splash")
        for setting in (f'KERNEL_CMDLINE[default]="{line}"', f'KERNEL_CMDLINE[default]+="{line}"',
                        f'KERNEL_CMDLINE[default] += "{line}"', f'  KERNEL_CMDLINE["default"]+="{line}"'):
            with self.subTest(setting=setting):
                (self.root / "etc/default/limine").write_text(f'ESP_PATH="/boot/efi"\n{setting}\n')
                check.check_boot(self.root)

    def test_command_line_refusals(self):
        line = f"root=UUID={check.ROOT_UUID} rw rootflags=subvol=@ rootfstype=btrfs quiet"
        cases = {
            "two lines": (f'KERNEL_CMDLINE[default]+="{line}"\nKERNEL_CMDLINE[default]+="splash"\n', "one generated"),
            "a set and an extended line": (f'KERNEL_CMDLINE[default]="{line}"\nKERNEL_CMDLINE[default]+="splash"\n',
                                           "one generated"),
            "an unquoted line": (f'KERNEL_CMDLINE[default]+={line.split()[0]}\n', "unreadable"),
            "the kernel's own key": (f'KERNEL_CMDLINE[default]+="{line}"\nKERNEL_CMDLINE[{check.KERNEL}]+="quiet"\n',
                                     f"replaces the {check.KERNEL}"),
            "an extended line without the root": ('KERNEL_CMDLINE[default]+="rw quiet splash"\n', "lacks root=UUID="),
        }
        for name, (text, pattern) in cases.items():
            with self.subTest(name):
                (self.root / "etc/default/limine").write_text(text)
                with self.assertRaisesRegex(check.CheckError, pattern):
                    check.check_boot(self.root)

    def test_command_line_with_drop_ins(self):
        """check_boot reads the line limine-entry-tool composes, drop-ins included."""
        line = f"root=UUID={check.ROOT_UUID} rw rootflags=subvol=@ rootfstype=btrfs quiet"
        (self.root / "etc/default/limine").write_text(f'KERNEL_CMDLINE[default]+="{line}"\n')
        drop_ins = self.root / "etc/limine-entry-tool.d"
        drop_ins.mkdir(parents=True)
        drop_in = drop_ins / "omarchy-defaults.conf"
        drop_in.write_text('KERNEL_CMDLINE[default]+=" quiet splash"\nKERNEL_CMDLINE[default]+=" initramfs_async=0"\n')
        check.check_boot(self.root)
        evil = "root=UUID=00000000-0000-0000-0000-000000000000"
        cases = {
            "a second root": (f'KERNEL_CMDLINE[default]+=" {evil}"\n', "unsafe"),
            "encryption": ('KERNEL_CMDLINE[default]+=" rd.luks.name=x=root"\n', "unsafe"),
            "ro": ('KERNEL_CMDLINE[default]+=" ro"\n', "unsafe"),
            "the kernel's own key": (f'KERNEL_CMDLINE[{check.KERNEL}]+="quiet"\n', f"replaces the {check.KERNEL}"),
        }
        for name, (text, pattern) in cases.items():
            with self.subTest(name):
                (drop_ins / "50-extra.conf").write_text(text)
                with self.assertRaisesRegex(check.CheckError, pattern):
                    check.check_boot(self.root)
        with self.subTest("the defaults resetting it"):
            (drop_ins / "50-extra.conf").write_text(f'KERNEL_CMDLINE[default]+=" {evil}"\n')
            (self.root / "etc/default/limine").write_text(f'KERNEL_CMDLINE[default]="{line}"\n')
            check.check_boot(self.root)


class SyncDatabasesTest(unittest.TestCase):
    """First boot resolves packages offline from the sync databases the image keeps."""

    REPOSITORIES = ("omarchy", "core", "extra", "alarm", "aur")

    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        (self.root / "etc").mkdir()
        (self.root / "etc/pacman.conf").write_text(
            "[options]\nSigLevel = Required DatabaseOptional\n"
            + "".join(f"\n[{name}]\nInclude = /etc/pacman.d/mirrorlist\n" for name in self.REPOSITORIES)
            + "\n# [core-debug]\n")
        self.sync = self.root / "var/lib/pacman/sync"
        self.sync.mkdir(parents=True)
        for name in self.REPOSITORIES:
            (self.sync / f"{name}.db").write_bytes(b"db")

    def test_one_database_per_configured_repository(self):
        check.check_sync_databases(self.root)

    def test_refusals(self):
        cases = (
            ("no sync databases", lambda: shutil.rmtree(self.sync), "keeps no pacman sync databases"),
            ("a missing one", lambda: (self.sync / "aur.db").unlink(), "are not its pacman.conf's"),
            ("the build's candidates", lambda: (self.sync / "omarchy-candidates.db").write_bytes(b"db"),
             "are not its pacman.conf's"),
            ("the empty fork placeholder", lambda: (self.sync / "omarchy-aarch64.db").write_bytes(b"db"),
             "are not its pacman.conf's"),
            ("a leftover lock", lambda: (self.sync / "db.lck").write_bytes(b""), "are not its pacman.conf's"),
            ("an empty database", lambda: (self.sync / "core.db").write_bytes(b""), "not a regular, non-empty file"),
            ("a linked database", lambda: ((self.sync / "core.db").unlink(), (self.sync / "core.db").symlink_to("extra.db")),
             "not a regular, non-empty file"),
        )
        for label, edit, message in cases:
            with self.subTest(label):
                self.setUp()
                edit()
                with self.assertRaisesRegex(check.CheckError, message):
                    check.check_sync_databases(self.root)


class ImagePackagesTest(unittest.TestCase):
    def test_an_image_needs_the_aurora_tools(self):
        packages = set(check.IMAGE_PACKAGES)
        self.assertEqual(check.missing_image_packages(packages), [])
        self.assertEqual(check.missing_image_packages(packages - {"aurora-scripts", "aurora-fwextract"}),
                         ["aurora-fwextract", "aurora-scripts"])

    def test_an_older_image_carries_the_asahi_names(self):
        packages = set(check.IMAGE_PACKAGES) - {"aurora-scripts", "aurora-fwextract"} | {"asahi-scripts", "asahi-fwextract"}
        self.assertEqual(check.missing_image_packages(packages), [])


class EspGeneratorTest(unittest.TestCase):
    """fstab's shared IDs are only safe with the generator in place (#219)."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.installed = self.root / check.ESP_GENERATOR
        self.installed.parent.mkdir(parents=True)
        shutil.copyfile(ROOT / "builder/omarchy-esp-generator", self.installed)
        self.installed.chmod(0o755)

    def tearDown(self):
        self.tmp.cleanup()

    def test_the_builder_generator_passes(self):
        check.check_esp_generator(self.root)

    def test_a_missing_generator_is_refused(self):
        self.installed.unlink()
        with self.assertRaisesRegex(check.CheckError, "is missing"):
            check.check_esp_generator(self.root)

    def test_a_generator_that_does_not_run_is_refused(self):
        self.installed.chmod(0o644)
        with self.assertRaisesRegex(check.CheckError, "not mode 0755"):
            check.check_esp_generator(self.root)

    def test_another_generator_is_refused(self):
        self.installed.write_bytes(self.installed.read_bytes() + b"# changed\n")
        with self.assertRaisesRegex(check.CheckError, "is not builder/omarchy-esp-generator"):
            check.check_esp_generator(self.root)


if __name__ == "__main__":
    unittest.main()
