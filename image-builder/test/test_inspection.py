#!/usr/bin/env python3
"""Inspection fails an image whose boot components are missing or differ from the set."""
import hashlib
import json
import os
import re
from pathlib import Path
import json
import shutil
import sys
import tempfile
import unittest
import zlib

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fixtures  # noqa: E402

inspection = fixtures.load("inspection", "builder/inspection.py")
inspection.OWNER_UID = os.geteuid()
CHECKS = ("candidate-versions", "runtime-sources", "boot-loader", "minimum-versions", "refused-packages", "apple-packages", "installed-boot-payloads",
          "candidate-files", "package-mtrees",
          "m1n1-stage2", "ctxr-uboot", "aurora-device-trees", "limine-uki", "embedded-initramfs", "display-gate-modules", "boot-splash", "boot-maintenance",
          "image-target", "first-boot", "snapshots", "pacman-config", "installed-system", "speaker-routing", "factory")
# Fixture roots live on whatever filesystem the tests run on: these paths stand in for btrfs subvolumes.
SUBVOLUMES: set[Path] = set()
real_is_subvolume = inspection.is_subvolume
inspection.is_subvolume = lambda path: path in SUBVOLUMES


class InspectionTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.base = Path(cls.tmp.name)
        cls.signer = fixtures.Signer(cls.base / "signer")
        receipt = fixtures.make_set(cls.base / "set", cls.signer)
        cls.candidates = cls.base / "candidates"
        fixtures.import_set(cls.base / "set", cls.candidates, cls.signer, receipt)
        cls.good = cls.base / "root"
        fixtures.make_root(cls.good, cls.candidates)
        cls.summary = __import__("json").loads((cls.candidates / "import.json").read_text())

    @classmethod
    def tearDownClass(cls):
        cls.signer.close()
        for path in cls.base.rglob("*"):
            if path.is_dir() and not path.is_symlink():
                path.chmod(0o700)
        cls.tmp.cleanup()

    def setUp(self):
        work = Path(tempfile.mkdtemp(dir=self.base))
        self.root = work / "root"
        shutil.copytree(self.good, self.root, symlinks=True)
        self.factory = work / "factory"
        fixtures.make_factory(self.factory, self.root, self.summary)
        SUBVOLUMES.clear()
        SUBVOLUMES.add(self.root / ".snapshots")

    def inspect(self, candidates=None):
        return inspection.inspect(self.root, candidates or self.candidates, "edge", self.factory,
                                  trust=self.signer.trust)

    def assertFails(self, check, pattern, candidates=None):
        report = self.inspect(candidates)
        self.assertEqual(report["result"], "failed")
        self.assertEqual(report["checks"][check]["result"], "failed", report["checks"][check])
        self.assertRegex(report["checks"][check]["detail"], pattern)
        return report

    def stage2(self, m1n1=None, dtbs=None, uboot=None, tail=b""):
        m1n1 = m1n1 if m1n1 is not None else fixtures.default_contents()["m1n1-aurora"]["usr/lib/asahi-boot/m1n1.bin"]
        uboot = uboot if uboot is not None else fixtures.default_contents()["uboot-aurora"]["usr/lib/asahi-boot/u-boot-nodtb.bin"]
        if dtbs is None:
            dtbs = sorted(["s8000-n66", *fixtures.MODELS], key=str.encode)
        compressor = zlib.compressobj(wbits=31)
        data = m1n1 + b"".join(fixtures.dtb(name) for name in dtbs) + compressor.compress(uboot) + compressor.flush() + tail
        (self.root / "boot/efi/m1n1/boot.bin").write_bytes(data)

    def test_missing_corrupt_and_replaced_integrity_references_fail(self):
        import gzip
        entry = next((self.root / 'var/lib/pacman/local').glob('linux-aurora-*')) / 'mtree'
        original = entry.read_bytes()
        for data, reason in [(None, 'no installed mtree'), (b'not gzip', 'invalid compressed mtree'),
                             (gzip.compress(b'#mtree\n./changed sha256digest=' + b'0' * 64 + b'\n'),
                              'differs from its source')]:
            with self.subTest(reason=reason):
                if data is None:
                    entry.unlink()
                else:
                    entry.write_bytes(data)
                self.assertFails('package-mtrees', reason)
                entry.write_bytes(original)

    def test_source_package_without_mtree_is_rejected_even_with_installed_reference(self):
        candidates = inspection.Candidates(self.candidates)
        listing = candidates.listing(inspection.KERNEL)
        candidates._listings[inspection.KERNEL] = [p for p in listing if p != '.MTREE']
        with self.assertRaisesRegex(inspection.InspectionError, 'source package has no .MTREE'):
            inspection.check_package_mtrees(self.root, candidates)

    def test_image_built_from_the_set_passes_inspection(self):
        report = self.inspect()
        self.assertEqual(sorted(report["checks"]), sorted(CHECKS))
        for check in CHECKS:
            self.assertEqual(report["checks"][check]["result"], "passed", (check, report["checks"][check]))
        self.assertEqual(report["result"], "passed")
        # The kernel carries the edge-only trees too; stage 2 takes every tree it ships.
        self.assertEqual(report["m1n1_stage2"]["device_trees"], len(fixtures.MODELS) + 1)
        # An edge image (the fixture's lane) admits the edge-only Macs as well.
        self.assertEqual(report["supported_models"], sorted(fixtures.MODELS))
        # Counted from the manifest rather than the policy the check reads, so a
        # bucket losing a board cannot agree with itself.
        qualified = [
            identifier
            for identifier, record in json.loads(
                (fixtures.ROOT.parent / "scripts/supported-models.json").read_text()
            )["macs"].items()
            if record.get("qualified") in ("edge", "rc", "stable")
        ]
        self.assertEqual(len(report["supported_models"]), len(qualified))
        self.assertNotIn("hardware_profile", report)
        self.assertEqual(report["hardware_setup"], "build")

    def test_every_supported_mac_comes_from_the_policy_and_needs_its_kernel_tree(self):
        candidates = inspection.Candidates(self.candidates)
        boot_owner = candidates.boot_owners["usr/lib/asahi-boot/u-boot-nodtb.bin"]
        self.assertEqual(boot_owner, "uboot-aurora")
        self.assertFalse([p for p in candidates.listing(boot_owner) if "/dtb/" in p])
        for tree in ("t8140-j700", "t8122-j613", "t6034-j516m", "t8103-j274"):
            with self.subTest(tree):
                candidates.dtbs = lambda tree=tree: [p for p in inspection.Candidates.dtbs(candidates)
                                                     if not p.endswith(f"/{tree}.dtb")]
                with self.assertRaisesRegex(inspection.InspectionError, f"lacks device trees for {tree}"):
                    inspection.check_supported_models(self.root, candidates, {}, fixtures.POLICY)

    def test_a_set_recording_a_hardware_profile_is_refused(self):
        imported = self.root.parent / "profile-import"
        shutil.copytree(self.candidates, imported)
        summary = imported / "import.json"
        summary.chmod(0o644)
        value = __import__("json").loads(summary.read_text())
        value["hardware_profile"] = "neo"
        summary.write_text(__import__("json").dumps(value))
        with self.assertRaisesRegex(inspection.InspectionError, "retired hardware profile"):
            inspection.Candidates(imported)

    def uki_with_initramfs_modules(self, *modules):
        """The image's UKI with an initramfs carrying MODULES as packaged .ko files."""
        uki = self.root / "boot/efi/EFI/Linux/omarchy_linux-aurora.efi"
        sections = dict(inspection.limine.pe_sections(uki))
        extra = fixtures.initramfs({f"usr/lib/modules/{fixtures.RELEASE}/kernel/drivers/{m}.ko": b"ko" for m in modules})
        sections[".initrd"] = sections[".initrd"] + extra
        uki.write_bytes(fixtures.pe_image(sections))

    def display_gate_dropin(self):
        dropin = self.root / inspection.DISPLAY_GATE_DROPIN
        dropin.parent.mkdir(parents=True, exist_ok=True)
        dropin.write_text("MODULES+=(phy-apple-t6040-usb2 mux-apple-display-crossbar atc-t6050-dp phy-apple-atc phy-apple-dptx)\n")

    def test_an_image_without_the_display_gate_dropin_holds_no_modules(self):
        # Today's lanes: the kernel ships some gate modules, but omarchy-mac-boot has no drop-in yet.
        candidates = inspection.Candidates(self.candidates)
        candidates._listings[inspection.KERNEL] = candidates.listing(inspection.KERNEL) + [
            f"usr/lib/modules/{fixtures.RELEASE}/kernel/drivers/phy/apple/phy-apple-dptx.ko.zst"]
        self.assertIn("no display gate drop-in", inspection.check_display_gate_modules(self.root, candidates))

    def test_a_kernel_without_display_gate_modules_needs_none(self):
        self.display_gate_dropin()
        self.assertIn("ships none", inspection.check_display_gate_modules(self.root, inspection.Candidates(self.candidates)))

    def test_the_display_gate_modules_a_kernel_ships_must_be_in_the_initramfs(self):
        # out6: the J616s DP PHY was on the root only, so the first boot's display gate gave up.
        self.display_gate_dropin()
        shipped = [f"usr/lib/modules/{fixtures.RELEASE}/kernel/drivers/phy/apple/{m}.ko.zst"
                   for m in ("phy-apple-t6040-usb2", "mux-apple-display-crossbar", "atc_t6050_dp", "phy-apple-atc",
                             "phy-apple-dptx")]
        candidates = inspection.Candidates(self.candidates)
        listing = candidates.listing(inspection.KERNEL)
        candidates._listings[inspection.KERNEL] = listing + shipped
        with self.assertRaisesRegex(inspection.InspectionError, "lacks the display gate's .*phy-apple-t6040-usb2"):
            inspection.check_display_gate_modules(self.root, candidates)
        self.uki_with_initramfs_modules("mux-apple-display-crossbar", "atc-t6050-dp", "phy-apple-atc", "phy-apple-dptx")
        with self.assertRaisesRegex(inspection.InspectionError, r"lacks the display gate's phy-apple-t6040-usb2 \("):
            inspection.check_display_gate_modules(self.root, candidates)
        self.uki_with_initramfs_modules("phy_apple_t6040_usb2")
        self.assertIn("phy-apple-t6040-usb2", inspection.check_display_gate_modules(self.root, candidates))

    def test_an_image_without_the_confined_stage2_needs_no_ctxr_uboot(self):
        report = self.inspect()
        self.assertEqual(report["checks"]["ctxr-uboot"]["result"], "passed")
        self.assertIn("no confined Stage 2", report["checks"]["ctxr-uboot"]["detail"])

    def confined_candidates(self, uboot=b"u-boot"):
        """The fixture set as an aura set: aura's boot object and the given U-Boot."""
        candidates = inspection.Candidates(self.candidates)
        candidates.loader = {"stage2": "aura", "stage1": "m1n1-aurora"}
        member = candidates.member
        staged = {"usr/share/aura/stage1/aura-boot.macho": b"aura boot object",
                  "usr/lib/asahi-boot/u-boot-nodtb.bin": uboot}
        candidates.member = lambda name, path: staged[path] if path in staged else member(name, path)
        return candidates

    def stage_confined(self, confined=None, macho=b"aura boot object"):
        stage2 = (self.root / "boot/efi/m1n1/boot.bin").read_bytes()
        (self.root / "boot/efi/m1n1/boot-ctxr.bin").write_bytes(stage2 if confined is None else confined)
        path = self.root / "boot/efi/aurora/stage1.macho"
        path.unlink(missing_ok=True)
        if macho is not None:
            path.write_bytes(macho)

    def test_the_confined_stage2_needs_a_uboot_that_reads_the_ctxr_window(self):
        # A J616s booted on one CPU with uboot-aurora d30213e, which predates u-boot#32.
        self.stage_confined()
        self.assertFails("ctxr-uboot", "not aura")
        with self.assertRaisesRegex(inspection.InspectionError, "aurora-silicon/u-boot#32"):
            inspection.check_ctxr_uboot(self.root, self.confined_candidates())
        candidates = self.confined_candidates(b"u-boot " + inspection.CTXR_WINDOW_PROPERTY)
        self.assertIn("u-boot#32", inspection.check_ctxr_uboot(self.root, candidates))

    def test_the_staged_m4_boot_payloads_must_be_the_sets(self):
        # What an execute-window Mac loads is the staged copies, so a stale one is caught.
        stage2 = (self.root / "boot/efi/m1n1/boot.bin").read_bytes()
        candidates = self.confined_candidates(b"u-boot " + inspection.CTXR_WINDOW_PROPERTY)
        for confined, macho, message in ((stage2 + b"stale", b"aura boot object", "the inspected common bundle"),
                                         (None, b"another boot object", "the authenticated aura package"),
                                         (None, None, "the authenticated aura package")):
            with self.subTest(message=message, macho=macho):
                self.stage_confined(confined, macho)
                with self.assertRaisesRegex(inspection.InspectionError, message):
                    inspection.check_ctxr_uboot(self.root, candidates)

    def test_the_j700_boot_payloads_must_be_the_sets(self):
        for rel, data in (("boot/efi/aurora/stage1-j700.bin", b"another stage 1"),
                          ("boot/efi/m1n1/boot-j700.bin", b"another stage 2")):
            with self.subTest(rel):
                self.setUp()
                (self.root / rel).write_bytes(data)
                self.assertFails("installed-boot-payloads", "J700 Stage")

    def test_speakerguardd_starts_only_for_the_j700_and_speakersafetyd_skips_it(self):
        self.assertIn("starts only for AppleJ700", self.inspect()["checks"]["speaker-routing"]["detail"])

        def rules():
            return self.root / "usr/lib/udev/rules.d/95-speakerguardd.rules"

        def guard():
            return self.root / "usr/lib/systemd/system/speakersafetyd.service.d/50-j700-guard.conf"

        def enable():
            wants = self.root / "etc/systemd/system/multi-user.target.wants"
            wants.mkdir(parents=True, exist_ok=True)
            (wants / "speakerguardd.service").symlink_to("/usr/lib/systemd/system/speakerguardd.service")

        cases = (
            ("for more than the AppleJ700 codec", lambda: rules().write_text(
                rules().read_text().replace('ATTRS{id}=="AppleJ700", TAG', 'ATTRS{id}=="AppleJ*", TAG'))),
            ("no udev rule starts", lambda: rules().write_text(
                "\n".join(line for line in rules().read_text().splitlines() if "SYSTEMD_WANTS" not in line))),
            ("90-speaker.rules:1 starts speakerguardd.service for more than", lambda: fixtures.write(
                self.root, "etc/udev/rules.d/90-speaker.rules",
                'SUBSYSTEM=="sound", ENV{SYSTEMD_WANTS}="speakerguardd.service"\n')),
            ("enabled for every Mac", enable),
            ("also runs on the J700", lambda: guard().unlink()),
            ("does not hold speakersafetyd", lambda: guard().write_text("[Service]\nExecCondition=/bin/true\n")),
            ("does not test for the J700", lambda: (self.root / "usr/lib/speakerguardd/use-feedback-guard")
                .write_text("#!/bin/sh\nexit 0\n")),
        )
        for pattern, change in cases:
            with self.subTest(pattern):
                self.setUp()
                change()
                self.assertFails("speaker-routing", re.escape(pattern))

    def test_m1n1_stage2_mismatches(self):
        cases = {
            "another m1n1": dict(m1n1=b"some other m1n1 build"),
            "a missing device tree": dict(dtbs=sorted(["s8000-n66", *fixtures.MODELS], key=str.encode)[:-1]),
            "device trees out of C order": dict(dtbs=sorted(["s8000-n66", *fixtures.MODELS], key=str.encode, reverse=True)),
            "an extra device tree": dict(dtbs=[*sorted(["s8000-n66", *fixtures.MODELS], key=str.encode), "t8152-j804"]),
            "another U-Boot": dict(uboot=b"stock asahi u-boot"),
            "trailing bytes": dict(tail=b"\x00\x01binary"),
            "options the image does not set": dict(tail=b"chosen.bootargs=init=/bin/sh\n"),
            "junk before U-Boot": dict(uboot=b"", tail=b""),
        }
        for name, change in cases.items():
            with self.subTest(name):
                self.stage2(**change)
                self.assertFails("m1n1-stage2", "m1n1|device tree|U-Boot")

    def test_missing_stage2(self):
        (self.root / "boot/efi/m1n1/boot.bin").unlink()
        self.assertFails("m1n1-stage2", "not a regular file")

    def test_installed_payload_differs_from_the_set(self):
        (self.root / "usr/lib/asahi-boot/u-boot-nodtb.bin").write_bytes(b"patched")
        self.assertFails("installed-boot-payloads", "u-boot-nodtb.bin")

    def test_a_set_file_rewritten_during_the_build(self):
        for rel in ("usr/lib/omarchy/initcpio/omarchy-mac-encrypt", "usr/share/libalpm/scripts/limine-apple-gate",
                    "usr/share/omarchy/default/limine/limine.conf"):
            with self.subTest(rel):
                self.setUp()
                (self.root / rel).write_bytes(b"#!/bin/bash\nexit 0\n")
                self.assertFails("candidate-files", re.escape(rel))

    def test_a_set_file_with_another_mode(self):
        (self.root / "usr/lib/omarchy/initcpio/omarchy-mac-encrypt").chmod(0o644)
        self.assertFails("candidate-files", "omarchy-mac-encrypt.*mode")

    def test_a_set_link_retargeted_or_replaced(self):
        cases = (("retargeted", lambda link: (link.unlink(), link.symlink_to("elsewhere"))),
                 ("replaced by a directory", lambda link: (link.unlink(), link.mkdir())))
        for name, change in cases:
            with self.subTest(name):
                self.setUp()
                change(self.root / f"usr/lib/modules/{fixtures.RELEASE}/source")
                self.assertFails("candidate-files", "source.*link")

    def test_m1n1_options_as_update_m1n1_reads_them(self):
        (self.root / "etc/m1n1.conf").write_text("chosen.asahi,efi-system-partition=EFI\ndisplay=1920x1080")
        self.assertEqual(self.inspect()["checks"]["m1n1-stage2"]["result"], "passed")

    def test_a_set_file_missing(self):
        (self.root / "usr/share/omarchy-mac/source-revision").unlink()
        self.assertFails("candidate-files", "source-revision")

    def test_limine_loader_is_not_its_packages(self):
        loader = fixtures.pe_image({".text": b"Another loader"})
        for rel in ("usr/share/limine/BOOTAA64.EFI", "boot/efi/EFI/BOOT/BOOTAA64.EFI"):
            (self.root / rel).write_bytes(loader)
        self.assertFails("boot-maintenance", "Limine loader")

    def test_mac_without_an_aurora_device_tree(self):
        policy = dict(fixtures.POLICY, device_trees=[*fixtures.POLICY["device_trees"], "t8152-j804"])
        report = {}
        with self.assertRaisesRegex(inspection.InspectionError, "t8152-j804"):
            inspection.check_supported_models(self.root, inspection.Candidates(self.candidates), report, policy)

    def test_an_edge_only_device_tree_is_required_on_edge_alone(self):
        policy = dict(fixtures.POLICY, edge_device_trees=["t8152-j804"])
        candidates = inspection.Candidates(self.candidates)
        for channel in (None, "rc", "stable"):
            with self.subTest(channel):
                inspection.check_supported_models(self.root, candidates, {}, policy, channel)
        with self.assertRaisesRegex(inspection.InspectionError, "t8152-j804"):
            inspection.check_supported_models(self.root, candidates, {}, policy, "edge")

    def test_limine_loader_menu_and_uki(self):
        esp = type("Esp", (), {"__truediv__": lambda _, rel: self.root / "boot/efi" / rel})()
        cases = {
            "loader": (lambda: (esp / "EFI/BOOT/BOOTAA64.EFI").write_bytes(fixtures.pe_image({".text": b"GRUB"})),
                       "ESP loader"),
            "menu": (lambda: (esp / "limine.conf").write_text("interface_branding: Omarchy Bootloader\n"),
                     "menu does not boot"),
            "hash": (lambda: (esp / "limine.conf").write_text(re.sub(r"#[0-9a-f]{128}", "#" + "0" * 128,
                                                                         (esp / "limine.conf").read_text())),
                     "hash differs"),
            "kernel": (lambda: (self.root / f"usr/lib/modules/{fixtures.RELEASE}/vmlinuz").write_bytes(b"MZ other"),
                       "release differs"),
            "identity": (lambda: (esp / "limine.conf").write_text(
                (esp / "limine.conf").read_text() + "comment: machine-id=" + "1" * 32 + "\n"), "machine identity"),
        }
        for name, (change, pattern) in cases.items():
            with self.subTest(name):
                self.setUp()
                change()
                self.assertFails("limine-uki", pattern)

    def limine_cmdline(self, defaults, uki, drop_ins=None, menu_cmdline=None):
        """Writes /etc/default/limine's command line lines DEFAULTS, the DROP_INS
        ({path: text}) and a UKI embedding UKI, then validates the Limine artifacts."""
        limine = inspection.limine
        fixtures.write(self.root, "etc/default/limine", 'ESP_PATH="/boot/efi"\n' + defaults)
        for rel, text in (drop_ins or {}).items():
            fixtures.write(self.root, rel, text)
        path = self.root / "boot/efi/EFI/Linux/omarchy_linux-aurora.efi"
        sections = limine.pe_sections(path)
        sections[".cmdline"] = uki.encode() + b" \n\0"
        data = fixtures.pe_image(sections)
        path.write_bytes(data)
        menu = self.root / "boot/efi/limine.conf"
        menu.write_text(menu.read_text().split("#")[0] + "#" + hashlib.blake2b(data).hexdigest() + "\n"
                        + (f"    cmdline: {menu_cmdline}\n" if menu_cmdline is not None else ""))
        return limine.validate_artifacts(self.root, "linux-aurora")

    def test_limine_command_line_composition_is_limine_entry_tools(self):
        """Each case's expected line is limine-entry-tool 1.40.0's --get-cmdline
        output for the same files (limine-mkinitcpio-hook 1.40.0-2)."""
        limine = inspection.limine
        usr, etc, conf = "usr/share/limine-entry-tool.d", "etc/limine-entry-tool.d", "etc/limine-entry-tool.conf"

        def line(operator, value):
            return f'KERNEL_CMDLINE[default]{operator}"{value}"\n'

        cases = {
            "= only": ({}, line("=", "base"), "base"),
            "+= only": ({}, line("+=", "base"), "base"),
            "= discards drop-ins": ({f"{etc}/10-a.conf": line("+=", "a")}, line("=", "base"), "base"),
            "one drop-in": ({f"{etc}/10-a.conf": line("+=", "dropin=1")}, line("+=", "base"), "base dropin=1"),
            "two drop-ins, in reverse": ({f"{etc}/10-a.conf": line("+=", "a"), f"{etc}/20-b.conf": line("+=", "b")},
                                         line("+=", "base"), "base b a"),
            "/usr, then /etc": ({f"{usr}/10-u.conf": line("+=", "u"), f"{etc}/10-e.conf": line("+=", "e")},
                                line("+=", "base"), "base e u"),
            "= in /etc resets /usr": ({f"{usr}/10-u.conf": line("+=", "u"), f"{etc}/10-e.conf": line("=", "e")},
                                      line("+=", "base"), "base e"),
            "= in a later drop-in resets": ({f"{etc}/10-a.conf": line("+=", "a"), f"{etc}/20-b.conf": line("=", "b")},
                                            line("+=", "base"), "base b"),
            "the conf file, after /usr": ({conf: line("+=", "conf"), f"{usr}/10-u.conf": line("+=", "u")},
                                          line("+=", "base"), "base conf u"),
            "the conf file, before /etc": ({conf: line("+=", "conf"), f"{etc}/10-x.conf": line("+=", "x")},
                                           line("+=", "base"), "base x conf"),
            "two default lines": ({}, line("+=", "base") + line("+=", "more"), "more base"),
            "spacing kept": ({f"{etc}/10-a.conf": 'KERNEL_CMDLINE[default] += "a b"\n'}, line("+=", "base  x"),
                             "base  x a b"),
            "an empty drop-in value": ({f"{etc}/10-a.conf": line("+=", "")}, line("+=", "base"), "base "),
        }
        for name, (files, defaults, expected) in cases.items():
            with self.subTest(name), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                for rel, text in files.items():
                    fixtures.write(root, rel, text)
                settings = limine.cmdline_sources(root, "linux-aurora") + limine.cmdline_settings(defaults, "defaults")
                self.assertEqual(limine.compose_cmdline(settings), expected)

    def test_limine_command_line_set_or_extended_by_drop_ins(self):
        base = self.inspect()["uki"]["cmdline"]
        etc, usr = "etc/limine-entry-tool.d", "usr/share/limine-entry-tool.d"
        two = {f"{etc}/10-a.conf": 'KERNEL_CMDLINE[default]+="a=1 x"\n',
               f"{etc}/20-b.conf": '# b\nKERNEL_CMDLINE[default] += "b=2"\n'}
        cases = {
            "set": (f'KERNEL_CMDLINE[default]="{base}"\n', base, {}),
            "set, drop-ins discarded": (f'KERNEL_CMDLINE[default]="{base}"\n', base, two),
            "extended, no drop-ins": (f'KERNEL_CMDLINE[default]+="{base}"\n', base, {}),
            "extended by one drop-in": (f'KERNEL_CMDLINE[default]+="{base}"\n', f"{base} dropin=1",
                                        {f"{etc}/10-a.conf": 'KERNEL_CMDLINE[default]+="dropin=1"\n'}),
            "extended by two, in reverse": (f'KERNEL_CMDLINE[default]+="{base}"\n', f"{base} b=2 a=1 x", two),
            "extended by /etc, /usr and the conf file": (
                f'KERNEL_CMDLINE[default] += "{base}"\n', f"{base} e c u",
                {f"{etc}/10-e.conf": 'KERNEL_CMDLINE[default]+="e"\n', f"{usr}/10-u.conf": 'KERNEL_CMDLINE[default]+="u"\n',
                 "etc/limine-entry-tool.conf": 'KERNEL_CMDLINE[default]+="c"\n'}),
            "a drop-in's = resetting": (f'KERNEL_CMDLINE[default]+="{base}"\n', f"{base} e",
                                        {f"{usr}/10-u.conf": 'KERNEL_CMDLINE[default]+="u"\n',
                                         f"{etc}/10-e.conf": 'KERNEL_CMDLINE[default]="e"\n'}),
        }
        for name, (defaults, uki, drop_ins) in cases.items():
            with self.subTest(name):
                self.setUp()
                sections = self.limine_cmdline(defaults, uki, drop_ins, menu_cmdline=uki)
                self.assertEqual(sections[".cmdline"], uki.encode() + b" \n\0")
                self.assertEqual(self.inspect()["checks"]["limine-uki"]["result"], "passed")

    def test_limine_command_line_refusals(self):
        limine = inspection.limine
        base = self.inspect()["uki"]["cmdline"]
        etc = "etc/limine-entry-tool.d"
        extend = f'KERNEL_CMDLINE[default]+="{base}"\n'
        two = {f"{etc}/10-a.conf": 'KERNEL_CMDLINE[default]+="a=1"\n',
               f"{etc}/20-b.conf": 'KERNEL_CMDLINE[default]+="b=2"\n'}
        evil = f"root=UUID={'0' * 8}-0000-0000-0000-{'0' * 12}"
        cases = {
            "two default lines": (extend + extend, f"{base} {base}", {}, "one generated"),
            "no default line": ("", "a=1", {f"{etc}/10-a.conf": 'KERNEL_CMDLINE[default]+="a=1"\n'}, "one generated"),
            "a kernel's own key": (extend + 'KERNEL_CMDLINE[linux-aurora]+="quiet"\n', base, {}, "replaces the linux-aurora"),
            "a drop-in's kernel key": (extend, base, {f"{etc}/10-k.conf": 'KERNEL_CMDLINE["linux-aurora"]+="k"\n'},
                                       "replaces the linux-aurora"),
            "the conf file's kernel key": (extend, base, {"etc/limine-entry-tool.conf": 'KERNEL_CMDLINE[linux-aurora]="k"\n'},
                                           "replaces the linux-aurora"),
            "an unreadable drop-in": (extend, f"{base} a", {f"{etc}/10-a.conf": 'KERNEL_CMDLINE[default]+="a" # c\n'},
                                      "unreadable"),
            "a quote inside a value": (extend, f'{base} a"b', {f"{etc}/10-a.conf": 'KERNEL_CMDLINE[default]+="a"b"\n'},
                                       "unreadable"),
            "a drop-in's single quotes": (extend, f"{base} a=' {evil} '",
                                          {f"{etc}/10-a.conf": f'KERNEL_CMDLINE[default]+="a=\' {evil} \'"\n'},
                                          "quotes or escapes"),
            "the defaults' single quotes": (f'KERNEL_CMDLINE[default]+="{base} a=\' {evil} \'"\n',
                                            f"{base} a=' {evil} '", {}, "quotes or escapes"),
            "a drop-in's backslash": (extend, f"{base} a=\\ b", {f"{etc}/10-a.conf": 'KERNEL_CMDLINE[default]+="a=\\ b"\n'},
                                      "quotes or escapes"),
            "a drop-in's encryption": (extend, f"{base} rd.luks.name=x=root",
                                       {f"{etc}/10-l.conf": 'KERNEL_CMDLINE[default]+="rd.luks.name=x=root"\n'}, "unsafe"),
            "a drop-in's second root": (extend, f"{base} {evil}",
                                        {f"{etc}/10-r.conf": f'KERNEL_CMDLINE[default]+="{evil}"\n'}, "unsafe"),
            "a drop-in's second rootfstype": (extend, f"{base} rootfstype=ext4 rootfstype=btrfs",
                                              {f"{etc}/10-t.conf": 'KERNEL_CMDLINE[default]+="rootfstype=ext4 rootfstype=btrfs"\n'},
                                              "unsafe"),
            "a drop-in's ro": (extend, f"{base} ro", {f"{etc}/10-r.conf": 'KERNEL_CMDLINE[default]+="ro"\n'}, "unsafe"),
            "a UKI missing a drop-in word": (extend, f"{base} b=2", two, "drop-ins"),
            "a UKI with an extra word": (extend, f"{base} b=2 a=1 c=3", two, "drop-ins"),
            "a UKI with the drop-ins in file order": (extend, f"{base} a=1 b=2", two, "drop-ins"),
            "a UKI with drop-in words before the defaults": (extend, f"b=2 a=1 {base}", two, "drop-ins"),
            "a UKI keeping words a drop-in's = reset": (
                extend, f"{base} b=2 a=1",
                {**two, f"{etc}/20-b.conf": 'KERNEL_CMDLINE[default]="b=2"\n'}, "drop-ins"),
            "a UKI ignoring the conf file": (extend, base, {"etc/limine-entry-tool.conf": 'KERNEL_CMDLINE[default]+="c"\n'},
                                             "drop-ins"),
            "a UKI with words no drop-in adds": (extend, f"{base} c=3", {}, "finalized defaults"),
            "a set line with drop-ins": (f'KERNEL_CMDLINE[default]="{base}"\n', f"{base} b=2 a=1", two, "finalized defaults"),
        }
        for name, (defaults, uki, drop_ins, pattern) in cases.items():
            with self.subTest(name):
                self.setUp()
                with self.assertRaisesRegex(limine.ContractError, pattern):
                    self.limine_cmdline(defaults, uki, drop_ins)
        with self.subTest("a drop-in that is a link"):
            self.setUp()
            (self.root / etc).mkdir(parents=True)
            (self.root / etc / "10-a.conf").symlink_to("/dev/null")
            with self.assertRaisesRegex(limine.ContractError, "not a regular file"):
                self.limine_cmdline(extend, base)
        with self.subTest("a menu override of the verified line"):
            self.setUp()
            with self.assertRaisesRegex(limine.ContractError, "overrides the verified"):
                self.limine_cmdline(extend, f"{base} b=2 a=1", two, menu_cmdline=base)

    def test_limine_menu_command_line_is_the_form_limine_entry_tool_writes(self):
        """Omarchy's drop-in leads its values with a space and repeats words: the
        UKI keeps the composed line as is (limine-entry-tool 1.40.0's output for
        these files); --add-uki writes the menu's cmdline: without repeated words
        or extra spaces."""
        limine = inspection.limine
        base = self.inspect()["uki"]["cmdline"]
        drop_in = {"etc/limine-entry-tool.d/omarchy-defaults.conf":
                   'TARGET_OS_NAME="Omarchy"\n\n'
                   'KERNEL_CMDLINE[default]+=" quiet splash loglevel=0 systemd.show_status=false"\n\n'
                   '# Unpack synchronously.\nKERNEL_CMDLINE[default]+=" initramfs_async=0"\n'}
        defaults = f'KERNEL_CMDLINE[default]+="{base}"\n'
        raw = f"{base}  initramfs_async=0  quiet splash loglevel=0 systemd.show_status=false"
        cleaned = f"{base} initramfs_async=0 systemd.show_status=false"
        for name, menu in (("the menu's form", cleaned), ("no menu override", None)):
            with self.subTest(name):
                self.setUp()
                sections = self.limine_cmdline(defaults, raw, drop_in, menu_cmdline=menu)
                self.assertEqual(sections[".cmdline"], raw.encode() + b" \n\0")
                self.assertEqual(self.inspect()["checks"]["limine-uki"]["result"], "passed")
        for name, menu in (("the UKI's raw line", raw), ("a word missing", cleaned.replace(" initramfs_async=0", "")),
                           ("an extra word", cleaned + " nomodeset"), ("another order", f"initramfs_async=0 {base}")):
            with self.subTest(name):
                self.setUp()
                with self.assertRaisesRegex(limine.ContractError, "overrides the verified"):
                    self.limine_cmdline(defaults, raw, drop_in, menu_cmdline=menu)
        with self.subTest("a repeated root, which the menu's form would hide"):
            self.setUp()
            root = next(word for word in base.split() if word.startswith("root="))
            repeated = {"etc/limine-entry-tool.d/10-root.conf": f'KERNEL_CMDLINE[default]+=" {root}"\n'}
            with self.assertRaisesRegex(limine.ContractError, "unsafe"):
                self.limine_cmdline(defaults, f"{base}  {root}", repeated, menu_cmdline=base)
        self.assertEqual(limine.menu_cmdline(raw), cleaned)

    def test_built_command_line_is_limine_entry_tools(self):
        limine = inspection.limine
        uki = self.root / "boot/efi/EFI/Linux/omarchy_linux-aurora.efi"
        line = limine.pe_sections(uki)[".cmdline"][:-3].decode()
        limine.check_built_cmdline(uki, line)
        for expected in ("", line + " a=1", line.replace(" splash", ""), line + "\nother"):
            with self.subTest(expected=expected), self.assertRaises(limine.ContractError):
                limine.check_built_cmdline(uki, expected)

    def test_embedded_initramfs_without_the_boot_packages_hooks(self):
        limine = inspection.limine
        members = {name: b"x" for name in limine.INITRD_FILES if "omarchy-mac-encrypt" not in name}
        members.update(limine.INITRD_LINKS)
        uki = self.root / "boot/efi/EFI/Linux/omarchy_linux-aurora.efi"
        sections = limine.pe_sections(uki)
        sections[".initrd"] = fixtures.initramfs(members)
        data = fixtures.pe_image(sections)
        uki.write_bytes(data)
        menu = self.root / "boot/efi/limine.conf"
        menu.write_text(menu.read_text().split("#")[0] + "#" + hashlib.blake2b(data).hexdigest() + "\n")
        self.assertFails("embedded-initramfs", "omarchy-mac-encrypt")

    def test_embedded_initramfs_accepts_published_boot_package_without_extra_root_gate(self):
        limine = inspection.limine
        extra_gate = "usr/lib/systemd/system/sysroot.mount.d/10-omarchy-mac-encrypt-required.conf"
        members = limine.initramfs_files(fixtures.good_initramfs(),
                                        set(limine.INITRD_FILES) | {extra_gate})
        members.update(limine.INITRD_LINKS)
        members.pop(extra_gate, None)
        self.replace_uki(initrd=fixtures.initramfs(members))
        report = self.inspect()
        self.assertEqual(report["checks"]["embedded-initramfs"]["result"], "passed",
                         report["checks"]["embedded-initramfs"])

    def replace_uki(self, initrd=None, cmdline=None):
        """Rebuilds the UKI with another initramfs or command line, keeping the menu's hash and
        /etc/default/limine in step so only the splash is wrong."""
        limine = inspection.limine
        uki = self.root / "boot/efi/EFI/Linux/omarchy_linux-aurora.efi"
        sections = limine.pe_sections(uki)
        if initrd is not None:
            sections[".initrd"] = initrd
        if cmdline is not None:
            sections[".cmdline"] = cmdline.encode() + b" \n\0"
            fixtures.write(self.root, "etc/default/limine", f'KERNEL_CMDLINE[default]="{cmdline}"\n')
        data = fixtures.pe_image(sections)
        uki.write_bytes(data)
        menu = self.root / "boot/efi/limine.conf"
        menu.write_text(menu.read_text().split("#")[0] + "#" + hashlib.blake2b(data).hexdigest() + "\n")

    def test_embedded_btrfs_must_run_on_target_without_build_host(self):
        limine = inspection.limine
        base = limine.initramfs_files(fixtures.good_initramfs(), set(limine.INITRD_FILES))
        base.update(limine.INITRD_LINKS)
        wrong_arch = bytearray(base["usr/bin/btrfs"])
        wrong_arch[18:20] = (62).to_bytes(2, "little")
        cases = (
            b'#!/bin/sh\nexec /run/omarchy-native-fs/bin/btrfs "$@"\n',
            bytes(wrong_arch),
            b"\x7fELF\x02\x01\x01",
        )
        for contents in cases:
            with self.subTest(contents=contents):
                self.replace_uki(initrd=fixtures.initramfs({**base, "usr/bin/btrfs": contents}))
                self.assertFails("embedded-initramfs", "btrfs is not an AArch64 ELF")

    def test_boot_splash(self):
        bgrt = b"# Administrator customizations go in this file\n[Daemon]\nTheme=bgrt\n"
        cmdline = self.inspect()["uki"]["cmdline"]
        cases = (
            ("the image's own theme", lambda: fixtures.write(self.root, "etc/plymouth/plymouthd.conf", bgrt),
             "image's Plymouth theme is bgrt"),
            ("no theme chosen, so the packaged bgrt",
             lambda: fixtures.write(self.root, "etc/plymouth/plymouthd.conf",
                                    b"# Administrator customizations go in this file\n#[Daemon]\n#Theme=fade-in\n"),
             "image's Plymouth theme is bgrt"),
            ("the initramfs's theme", lambda: self.replace_uki(
                initrd=fixtures.good_initramfs(fixtures.plymouth_members(config=bgrt))), "initramfs shows the bgrt"),
            ("an initramfs without the configuration", lambda: self.replace_uki(
                initrd=fixtures.good_initramfs(fixtures.plymouth_members(config=None))), "initramfs shows the bgrt"),
            ("an initramfs without Plymouth", lambda: self.replace_uki(initrd=fixtures.good_initramfs({})),
             "initramfs shows the unset"),
            ("an initramfs without the theme", lambda: self.replace_uki(
                initrd=fixtures.good_initramfs(fixtures.plymouth_members(theme=False))), "initramfs lacks"),
            ("a boot line that lets Plymouth fall back to text",
             lambda: self.replace_uki(cmdline=cmdline.replace(" plymouth.ignore-serial-consoles", "")),
             "lacks plymouth.ignore-serial-consoles"),
            ("a boot line without the splash", lambda: self.replace_uki(cmdline=cmdline.replace(" splash", "")),
             "lacks splash"),
        )
        for name, change, pattern in cases:
            with self.subTest(name):
                self.setUp()
                change()
                report = self.assertFails("boot-splash", pattern)
                self.assertEqual(report["failed_checks"], ["boot-splash"])

    def test_snapshots(self):
        snapshots = lambda: self.root / ".snapshots"
        cases = (
            ("flattened by the image copy", lambda: SUBVOLUMES.clear(), "plain directory"),
            ("carrying the build's snapshots", lambda: (snapshots() / "1/snapshot").mkdir(parents=True),
             "taken during the build"),
            ("without snapper's configuration", lambda: (self.root / "etc/snapper/configs/root").unlink(),
             "no snapper root configuration"),
            ("a file", lambda: (snapshots().rmdir(), snapshots().write_text("")), "not a directory"),
            ("missing, with nothing to create it", lambda: snapshots().rmdir(), "no deferred hardware step"),
        )
        for name, change, pattern in cases:
            with self.subTest(name):
                self.setUp()
                change()
                self.assertFails("snapshots", pattern)

    def test_snapshots_created_on_first_boot(self):
        (self.root / ".snapshots").rmdir()
        fixtures.write(self.root, "var/lib/omarchy/image/deferred-steps", "install/hardware/apple/snapshots-subvolume.sh\n")
        fixtures.write(self.root, "usr/bin/omarchy-provision-hardware", "#!/bin/bash\n", 0o755)
        (self.root / "etc/systemd/system/multi-user.target.wants/omarchy-provision-hardware.service").symlink_to(
            "/etc/systemd/system/omarchy-provision-hardware.service")
        report = self.inspect()
        self.assertEqual(report["checks"]["snapshots"]["result"], "passed", report["checks"]["snapshots"])
        self.assertIn("snapshots-subvolume.sh", report["checks"]["snapshots"]["detail"])

    def test_a_plain_directory_is_not_a_subvolume(self):
        self.assertFalse(real_is_subvolume(self.root / ".snapshots"))
        self.assertFalse(real_is_subvolume(self.root / "etc"))

    def test_audio_stack_missing(self):
        # The image fills each role with its Aurora replacement.
        for name, package in (("alsa-ucm-conf-asahi", "alsa-ucm-conf-aurora"), ("asahi-audio", "aurora-audio")):
            with self.subTest(name):
                self.setUp()
                shutil.rmtree(next((self.root / "var/lib/pacman/local").glob(f"{package}-*")))
                report = self.assertFails("installed-system", "packages-required-present")
                self.assertIn(name, report["installed_system"]["packages-required-present"]["detail"])

    def test_first_boot_packages_missing(self):
        # The image fills each role with its Aurora replacement.
        for name, package in (("vulkan-asahi", "vulkan-aurora"), ("asahi-bless", "aurora-bless")):
            with self.subTest(name):
                self.setUp()
                shutil.rmtree(next((self.root / "var/lib/pacman/local").glob(f"{package}-*")))
                report = self.assertFails("installed-system", "packages-required-present")
                self.assertIn(name, report["installed_system"]["packages-required-present"]["detail"])

    def test_bluetooth_enabled_by_a_deferred_hardware_step(self):
        (self.root / "etc/systemd/system/dbus-org.bluez.service").unlink()
        report = self.assertFails("installed-system", "unit-enabled-bluetooth")
        queue = self.root / "var/lib/omarchy/image/deferred-steps"
        queue.write_text("install/hardware/apple/audio.sh\ninstall/hardware/bluetooth.sh\n")
        report = self.inspect()
        self.assertEqual(report["checks"]["installed-system"]["result"], "passed", report["checks"]["installed-system"])
        self.assertIn("deferred install/hardware/bluetooth.sh",
                      report["installed_system"]["unit-enabled-bluetooth"]["detail"])

    def test_apple_package_list_by_either_name(self):
        install = self.root / "usr/share/omarchy/install"
        report = self.inspect()
        self.assertEqual(report["checks"]["apple-packages"]["result"], "passed", report["checks"]["apple-packages"])
        self.assertEqual(report["apple_package_list"], "omarchy-apple-silicon.packages")
        # omarchy-mac's compatibility link beside upstream's name.
        (install / "omarchy-apple.packages").symlink_to("omarchy-apple-silicon.packages")
        self.assertEqual(self.inspect()["apple_package_list"], "omarchy-apple-silicon.packages")
        # An older runtime's name alone.
        (install / "omarchy-apple.packages").unlink()
        (install / "omarchy-apple-silicon.packages").rename(install / "omarchy-apple.packages")
        report = self.inspect()
        self.assertEqual(report["checks"]["apple-packages"]["result"], "passed", report["checks"]["apple-packages"])
        self.assertEqual(report["apple_package_list"], "omarchy-apple.packages")
        self.assertIn("omarchy-apple.packages", report["checks"]["apple-packages"]["detail"])
        # The platform's name (omacom/omarchy e1b0e5e9b) alone.
        (install / "omarchy-apple.packages").rename(install / "omarchy-aarch64-apple.packages")
        report = self.inspect()
        self.assertEqual(report["checks"]["apple-packages"]["result"], "passed", report["checks"]["apple-packages"])
        self.assertEqual(report["apple_package_list"], "omarchy-aarch64-apple.packages")
        # A link by the platform's name is passed over for the list it names.
        (install / "omarchy-aarch64-apple.packages").rename(install / "omarchy-apple-silicon.packages")
        (install / "omarchy-aarch64-apple.packages").symlink_to("omarchy-apple-silicon.packages")
        self.assertEqual(self.inspect()["apple_package_list"], "omarchy-apple-silicon.packages")

    def test_apple_package_list_takes_the_lanes_tool_names(self):
        install = self.root / "usr/share/omarchy/install"
        (install / "omarchy-apple-silicon.packages").write_text("omarchy-mac\naurora-scripts\n")
        self.assertFails("apple-packages", "names packages that are not installed: aurora-scripts$")
        # A lane without the imports installs asahi-alarm's name for it.
        entry = self.root / "var/lib/pacman/local/asahi-scripts-1-1"
        entry.mkdir(parents=True)
        (entry / "desc").write_text("%NAME%\nasahi-scripts\n\n%VERSION%\n1-1\n\n")
        report = self.inspect()
        self.assertEqual(report["checks"]["apple-packages"]["result"], "passed", report["checks"]["apple-packages"])

    def test_apple_package_list_prefers_upstreams_name(self):
        install = self.root / "usr/share/omarchy/install"
        (install / "omarchy-apple.packages").write_text("omarchy-mac\nnot-installed\n")
        report = self.inspect()
        self.assertEqual(report["checks"]["apple-packages"]["result"], "passed", report["checks"]["apple-packages"])
        (install / "omarchy-apple-silicon.packages").write_text("# Apple\nomarchy-mac\n  # indented\nwf-recorder\n")
        self.assertFails("apple-packages", "omarchy-apple-silicon.packages names packages that are not installed: wf-recorder$")
        # The platform's name wins over apple-silicon's.
        (install / "omarchy-aarch64-apple.packages").write_text("omarchy-mac\n")
        report = self.inspect()
        self.assertEqual(report["checks"]["apple-packages"]["result"], "passed", report["checks"]["apple-packages"])
        self.assertEqual(report["apple_package_list"], "omarchy-aarch64-apple.packages")
        (install / "omarchy-aarch64-apple.packages").write_text("omarchy-mac\nnot-installed\n")
        self.assertFails("apple-packages", "omarchy-aarch64-apple.packages names packages that are not installed: not-installed$")

    def test_apple_package_list_accepts_only_exact_aurora_replacements(self):
        install = self.root / "usr/share/omarchy/install"
        (install / "omarchy-aarch64-apple.packages").write_text("omarchy-mac\nasahi-bless\n")
        local = self.root / "var/lib/pacman/local"
        for installed in (*local.glob("asahi-bless-*"), *local.glob("aurora-bless-*")):
            shutil.rmtree(installed)
        self.assertFails("apple-packages", "names packages that are not installed: asahi-bless$")
        fixtures.local_package(self.root, "aurora-bless", "0.4.4.aurora2-1", [], provides=("asahi-bless=0.4.4.aurora2",))
        report = self.inspect()
        self.assertEqual(report["checks"]["apple-packages"]["result"], "passed", report["checks"]["apple-packages"])
        shutil.rmtree(local / "aurora-bless-0.4.4.aurora2-1")
        fixtures.local_package(self.root, "aurora-bless", "0.4.4.aurora2-1", [])
        self.assertFails("apple-packages", "names packages that are not installed: asahi-bless$")
        shutil.rmtree(local / "aurora-bless-0.4.4.aurora2-1")
        fixtures.local_package(self.root, "bless-impostor", "1-1", [], provides=("asahi-bless",))
        self.assertFails("apple-packages", "names packages that are not installed: asahi-bless$")

    def test_apple_package_list_missing(self):
        install = self.root / "usr/share/omarchy/install"
        (install / "omarchy-apple-silicon.packages").unlink()
        self.assertFails("apple-packages", "the image ships no Apple package list")
        (install / "omarchy-apple.packages").symlink_to("omarchy-apple-silicon.packages")
        self.assertFails("apple-packages", "the image ships no Apple package list")
        (install / "omarchy-apple.packages").unlink()
        (install / "omarchy-apple-silicon.packages").write_text("# Apple\n\n")
        self.assertFails("apple-packages", "omarchy-apple-silicon.packages names no package")

    def test_installed_version_below_the_minimum(self):
        local = self.root / "var/lib/pacman/local"
        entry = next(local.glob("limine-mkinitcpio-hook-*"))
        (entry / "desc").write_text("%NAME%\nlimine-mkinitcpio-hook\n\n%VERSION%\n1.38.0-1.1\n\n")
        report = self.assertFails("minimum-versions", "below the minimum")
        self.assertEqual(report["checks"]["candidate-versions"]["result"], "failed")

    def test_runtime_sources_are_the_installed_revisions(self):
        report = self.inspect()
        self.assertEqual(report["runtime_sources"], {name: fixtures.SOURCE for name in
                                                     ("omarchy", "omarchy-mac", "omarchy-mac-boot", "omarchy-settings")})
        (self.root / "usr/share/omarchy-mac/source-revision").write_text("d" * 40 + "\n")
        self.assertFails("runtime-sources", "does not name")

    def test_refused_package_installed(self):
        fixtures.local_package(self.root, "linux-asahi", "6.16-1", [])
        self.assertFails("refused-packages", "linux-asahi")

    def test_grub_installed(self):
        fixtures.local_package(self.root, "grub", "2:2.16-1", [])
        self.assertFails("refused-packages", "grub")

    def test_maintenance_hook_without_the_apple_gate(self):
        hook = self.root / "etc/pacman.d/hooks/90-mkinitcpio-install.hook"
        hook.write_text("[Action]\nExec = /usr/share/libalpm/scripts/limine-mkinitcpio-install\n")
        self.assertFails("boot-maintenance", "incomplete")

    def test_image_target_manifest(self):
        good = fixtures.image_target(self.summary)
        for name, change, pattern in (
            ("missing", lambda p: p.unlink(), "missing"),
            ("another platform", lambda p: p.write_text(good.replace("apple-silicon", "qualcomm")), "apple-silicon"),
            ("writable", lambda p: p.chmod(0o666), "mode"),
            ("an older image's two lines", lambda p: p.write_text("format=1\nplatform=apple-silicon\n"),
             "does not record candidate_set, candidate_source_commit, builder_commit, builder_tree_clean, image_profile$"),
            ("a package set digest without a build time", lambda p: p.write_text(good.replace(f"built={fixtures.BUILT}\n", "")),
             "does not record built$"),
            ("a build time without a package set digest", lambda p: p.write_text(
                good.replace(f"package_set_sha256={fixtures.PACKAGE_SET_SHA256}\n", "")),
             "does not record package_set_sha256$"),
            ("a short package set digest", lambda p: p.write_text(
                good.replace(fixtures.PACKAGE_SET_SHA256, fixtures.PACKAGE_SET_SHA256[:12])), "package set digest"),
            ("an uppercase package set digest", lambda p: p.write_text(
                good.replace(fixtures.PACKAGE_SET_SHA256, "A" * 64)), "package set digest"),
            ("a local build time", lambda p: p.write_text(
                good.replace(fixtures.BUILT, "2026-09-28T13:04:05+10:00")), "UTC build time"),
            ("a build time without seconds", lambda p: p.write_text(
                good.replace(fixtures.BUILT, "2026-09-28T03:04Z")), "UTC build time"),
            ("an impossible build time", lambda p: p.write_text(
                good.replace(fixtures.BUILT, "2026-13-40T25:04:05Z")), "UTC build time"),
            ("a build time with a carriage return", lambda p: p.write_text(
                good.replace(fixtures.BUILT, fixtures.BUILT + "\r")), "UTC build time"),
            ("an empty build time", lambda p: p.write_text(good.replace(fixtures.BUILT, "")), "UTC build time"),
            ("a candidate set name with a space", lambda p: p.write_text(
                good.replace(f"candidate_set={self.summary['set']}", f"candidate_set={self.summary['set']} x")),
             "another candidate set"),
            ("another set", lambda p: p.write_text(good.replace(self.summary["set"], "apple-test-other")),
             "another candidate set"),
            ("another source commit", lambda p: p.write_text(
                good.replace(self.summary["source_commit"], "b" * 40)), "another candidate set"),
            ("no builder commit", lambda p: p.write_text(good.replace("c" * 40, "unknown")), "builder commit"),
            ("an unknown tree state", lambda p: p.write_text(good.replace("clean=true", "clean=yes")), "clean"),
            ("the lab profile", lambda p: p.write_text(good.replace("=test", "=lab")), "test profile"),
            ("a field twice", lambda p: p.write_text(good + "image_profile=test\n"), "twice"),
            ("a line without a value", lambda p: p.write_text(good + "stray\n"), "malformed"),
        ):
            with self.subTest(name):
                self.setUp()
                change(self.root / "var/lib/omarchy/image/target")
                self.assertFails("image-target", pattern)

    def test_image_target_records_the_images_provenance(self):
        report = self.inspect()
        self.assertEqual(report["checks"]["image-target"]["result"], "passed")
        self.assertEqual(report["image_target"], {
            "candidate_set": self.summary["set"], "candidate_source_commit": self.summary["source_commit"],
            "builder_commit": "c" * 40, "builder_tree_clean": "true", "image_profile": "test",
            "package_set_sha256": fixtures.PACKAGE_SET_SHA256, "built": fixtures.BUILT})
        self.assertIn(f"package set {fixtures.PACKAGE_SET_SHA256[:12]}, built {fixtures.BUILT}",
                      report["checks"]["image-target"]["detail"])

    def test_an_image_built_before_the_build_identity_passes(self):
        legacy = fixtures.image_target(self.summary).split("package_set_sha256=")[0]
        for tree in (self.root, self.factory):
            (tree / "var/lib/omarchy/image/target").write_text(legacy)
        report = self.inspect()
        self.assertEqual(report["checks"]["image-target"]["result"], "passed", report["checks"]["image-target"])
        self.assertEqual(report["checks"]["factory"]["result"], "passed", report["checks"]["factory"])
        self.assertIn("built before images recorded their build identity", report["checks"]["image-target"]["detail"])
        self.assertNotIn("package_set_sha256", report["image_target"])
        self.assertNotIn("built", report["image_target"])

    def test_image_target_keeps_the_runtimes_reading_rules(self):
        target = self.root / "var/lib/omarchy/image/target"
        target.write_text("# comment\n" + target.read_text() + "later_key=ignored\n")
        (self.factory / "var/lib/omarchy/image/target").write_bytes(target.read_bytes())
        self.assertEqual(self.inspect()["checks"]["image-target"]["result"], "passed")

    def test_image_target_profile_follows_the_build(self):
        target = self.root / "var/lib/omarchy/image/target"
        target.write_text(target.read_text().replace("=test", "=lab"))
        (self.factory / "var/lib/omarchy/image/target").write_bytes(target.read_bytes())
        report = inspection.inspect(self.root, self.candidates, "edge", self.factory, trust=self.signer.trust,
                                    profile="lab")
        self.assertEqual(report["checks"]["image-target"]["result"], "passed", report["checks"]["image-target"])
        release = dict(self.summary, candidate_only=False)
        self.assertEqual(inspection.image_profile("release", type("C", (), {"summary": release})()), "release")

    def test_factory(self):
        for name, change in (
            ("fresh-image state", lambda f: fixtures.write(f, "var/lib/omarchy/mac-first-boot/pending", b"")),
            ("owner state", lambda f: fixtures.write(f, "var/lib/omarchy/provisioning/pending", b"")),
            ("another set", lambda f: fixtures.write(f, "var/lib/omarchy/factory-sealed", "format=2\ncandidate_set=x\n")),
            ("no image target", lambda f: (f / "var/lib/omarchy/image/target").unlink()),
            ("another image target", lambda f: fixtures.write(f, "var/lib/omarchy/image/target",
                                                              fixtures.image_target(self.summary, "lab"))),
            ("another build's identity", lambda f: fixtures.write(f, "var/lib/omarchy/image/target",
                fixtures.image_target(self.summary).replace(fixtures.BUILT, "2026-09-29T00:00:00Z"))),
            ("no build identity", lambda f: fixtures.write(f, "var/lib/omarchy/image/target",
                fixtures.image_target(self.summary).split("package_set_sha256=")[0])),
            ("a keyring", lambda f: (f / "etc/pacman.d/gnupg").mkdir(parents=True)),
        ):
            with self.subTest(name):
                self.setUp()
                change(self.factory)
                self.assertFails("factory", "@factory")

    def test_first_boot_contract(self):
        for rel, change, pattern in (
            ("var/lib/omarchy/mac-first-boot/deferred-steps", lambda p: p.write_text("install/hardware/all.sh\n"),
             "contract"),
            ("var/lib/omarchy/mac-first-boot/pending", lambda p: p.unlink(), "first boot"),
            ("var/lib/omarchy/limine.enabled", lambda p: p.unlink(), "Limine gate"),
            ("var/lib/omarchy/image/deferred-steps", lambda p: p.write_text("install/hardware/apple/audio.sh\n"),
             "never runs"),
        ):
            with self.subTest(rel):
                self.setUp()
                change(self.root / rel)
                self.assertFails("first-boot", pattern)

    def test_first_boot_never_adds_the_unsigned_repository(self):
        fixtures.write(self.root, "var/lib/omarchy/image/deferred-steps",
                       "install/hardware/vulkan.sh\ninstall/hardware/apple/pacman.sh\ninstall/hardware/apple/audio.sh\n")
        fixtures.write(self.root, "usr/bin/omarchy-provision-hardware", "#!/bin/bash\n", 0o755)
        (self.root / "etc/systemd/system/multi-user.target.wants/omarchy-provision-hardware.service").symlink_to(
            "/etc/systemd/system/omarchy-provision-hardware.service")
        self.assertFails("first-boot", "unsigned \\[omarchy-aarch64\\]")
        fixtures.write(self.root, "var/lib/omarchy/image/deferred-steps",
                       "install/hardware/vulkan.sh\ninstall/hardware/apple/audio.sh\n")
        report = self.inspect()
        self.assertEqual(report["checks"]["first-boot"]["result"], "passed", report["checks"]["first-boot"])

    def test_installed_pacman_config_trusts_no_unsigned_repository(self):
        conf = self.root / "etc/pacman.conf"
        good = conf.read_text()
        for name, extra, check in (
                ("fork repository", "\n[omarchy-aarch64]\nServer = https://github.com/omarchy-mac/"
                 "omarchy-pkgs-aarch64/releases/download/edge\n", "pacman-no-fork-or-build-repositories"),
                ("TrustAll", "\n[extra-trust]\nSigLevel = Optional TrustAll\nServer = https://example.invalid\n",
                 "pacman-no-trust-all")):
            with self.subTest(name):
                conf.write_text(good + extra)
                report = self.assertFails("installed-system", check)
                self.assertEqual(report["installed_system"][check]["result"], "failed")
        conf.write_text(good + "\n# SigLevel = Optional TrustAll\n")
        report = self.inspect()
        self.assertEqual(report["installed_system"]["pacman-no-trust-all"]["result"], "passed",
                         report["installed_system"]["pacman-no-trust-all"])

    def test_pacman_config_is_the_runtimes(self):
        (self.root / "etc/pacman.conf").write_text("[omarchy-candidates]\nServer = file:///work/repos\n")
        self.assertFails("pacman-config", "pacman.conf")

    def test_pacman_config_follows_the_runtimes_apple_silicon_template(self):
        templates = self.root / "usr/share/omarchy/default/pacman"
        apple = "[options]\nArchitecture = auto\n\n[omarchy]\nServer = https://pkgs.omarchy.org/edge/$arch\n"
        apple += "".join(f"\n[{r}]\nInclude = /etc/pacman.d/mirrorlist\n" for r in ("core", "extra", "alarm", "aur"))
        (templates / "apple-silicon").mkdir()
        (templates / "apple-silicon/pacman-edge.conf").write_text(apple)
        self.assertFails("pacman-config", "apple-silicon edge configuration")
        pinned = fixtures.test_image_pin.pinned(self.summary)
        (self.root / "etc/pacman.conf").write_bytes(fixtures.test_image_pin.render(apple.encode(), pinned))
        report = self.inspect()
        self.assertEqual(report["checks"]["pacman-config"]["result"], "passed", report["checks"]["pacman-config"])
        self.assertIn("apple-silicon edge pacman.conf", report["checks"]["pacman-config"]["detail"])

    def test_pacman_config_prefers_omarchy_macs_template(self):
        runtime = self.root / "usr/share/omarchy/default/pacman"
        apple = "[options]\nArchitecture = auto\n\n[omarchy]\nServer = https://pkgs.omarchy.org/edge/$arch\n"
        apple += "".join(f"\n[{r}]\nInclude = /etc/pacman.d/mirrorlist\n" for r in ("core", "extra", "alarm", "aur"))
        (runtime / "apple-silicon").mkdir()
        (runtime / "apple-silicon/pacman-edge.conf").write_text(apple)
        package = self.root / "usr/share/omarchy-mac/pacman"
        package.mkdir(parents=True)
        (package / "pacman-edge.conf").write_text(apple + "\n# omarchy-mac\n")
        pinned = fixtures.test_image_pin.pinned(self.summary)
        (self.root / "etc/pacman.conf").write_bytes(fixtures.test_image_pin.render(apple.encode(), pinned))
        self.assertFails("pacman-config", "omarchy-mac's apple-silicon edge configuration")
        (self.root / "etc/pacman.conf").write_bytes(fixtures.test_image_pin.render((apple + "\n# omarchy-mac\n").encode(), pinned))
        report = self.inspect()
        self.assertEqual(report["checks"]["pacman-config"]["result"], "passed", report["checks"]["pacman-config"])
        self.assertIn("omarchy-mac's apple-silicon edge pacman.conf", report["checks"]["pacman-config"]["detail"])

    def test_pacman_config_follows_the_runtimes_aarch64_apple_templates(self):
        runtime = self.root / "usr/share/omarchy/default/pacman"
        apple = "[options]\nArchitecture = auto\n\n[omarchy]\nServer = https://pkgs.omarchy.org/edge/$arch\n"
        apple += "".join(f"\n[{r}]\nInclude = /etc/pacman.d/mirrorlist\n" for r in ("core", "extra", "alarm", "aur"))
        for directory in (runtime / "apple-silicon", self.root / "usr/share/omarchy-mac/pacman"):
            directory.mkdir(parents=True)
            (directory / "pacman-edge.conf").write_text(apple + f"\n# {directory.name}\n")
        (runtime / "aarch64-apple").mkdir()
        (runtime / "aarch64-apple/pacman-edge.conf").write_text(apple)
        (runtime / "aarch64-apple/mirrorlist-edge").write_text("Server = https://arm-mirror.omarchy.org/$arch/$repo\n")
        pinned = fixtures.test_image_pin.pinned(self.summary)
        self.assertFails("pacman-config", "is not the runtime's aarch64-apple edge configuration")
        (self.root / "etc/pacman.conf").write_bytes(fixtures.test_image_pin.render(apple.encode(), pinned))
        self.assertFails("pacman-config", "mirrorlist is not the runtime's aarch64-apple edge mirror list")
        (self.root / "etc/pacman.d/mirrorlist").write_text("Server = https://arm-mirror.omarchy.org/$arch/$repo\n")
        report = self.inspect()
        self.assertEqual(report["checks"]["pacman-config"]["result"], "passed", report["checks"]["pacman-config"])
        self.assertIn("the runtime's aarch64-apple edge pacman.conf and the runtime's aarch64-apple mirror list",
                      report["checks"]["pacman-config"]["detail"])
        # Without a mirror list of its own, the aarch64-apple template takes the aarch64 one.
        (runtime / "aarch64-apple/mirrorlist-edge").unlink()
        self.assertFails("pacman-config", "mirrorlist is not the runtime's aarch64 edge mirror list")
        (self.root / "etc/pacman.d/mirrorlist").write_bytes((runtime / "aarch64/mirrorlist-edge").read_bytes())
        report = self.inspect()
        self.assertEqual(report["checks"]["pacman-config"]["result"], "passed", report["checks"]["pacman-config"])

    def test_pacman_config_needs_a_template(self):
        (self.root / "usr/share/omarchy/default/pacman/aarch64/pacman-edge.conf").unlink()
        self.assertFails("pacman-config", "the image ships no Apple Silicon pacman configuration for edge")

    def test_pacman_config_takes_a_single_aarch64_mirror_list(self):
        runtime = self.root / "usr/share/omarchy/default/pacman"
        mirrors = (runtime / "aarch64/mirrorlist-edge").read_text()
        (runtime / "aarch64/mirrorlist-edge").unlink()
        (runtime / "mirrorlist-aarch64").write_text(mirrors + "# one list for every channel\n")
        self.assertFails("pacman-config", "aarch64 edge mirror list")
        (self.root / "etc/pacman.d/mirrorlist").write_text(mirrors + "# one list for every channel\n")
        report = self.inspect()
        self.assertEqual(report["checks"]["pacman-config"]["result"], "passed", report["checks"]["pacman-config"])
        # With both layouts, the channel's own list wins, as build-mac-image writes it.
        (runtime / "aarch64/mirrorlist-edge").write_text(mirrors)
        self.assertFails("pacman-config", "aarch64 edge mirror list")
        (self.root / "etc/pacman.d/mirrorlist").write_text(mirrors)
        report = self.inspect()
        self.assertEqual(report["checks"]["pacman-config"]["result"], "passed", report["checks"]["pacman-config"])

    def test_test_image_keeps_the_sets_runtime(self):
        conf = (self.root / "etc/pacman.conf").read_text()
        self.assertIn("[options]\n" + fixtures.test_image_pin.MARK + "\n", conf)
        self.assertIn("\nIgnorePkg = omarchy omarchy-mac omarchy-mac-boot omarchy-settings\n", conf)
        self.assertRegex(self.inspect()["checks"]["pacman-config"]["detail"], "IgnorePkg = omarchy ")
        template = self.root / "usr/share/omarchy/default/pacman/aarch64/pacman-edge.conf"
        for name, text in (("unpinned", template.read_text()),
                           ("another pin", conf.replace("IgnorePkg = omarchy ", "IgnorePkg = "))):
            with self.subTest(name):
                (self.root / "etc/pacman.conf").write_text(text)
                self.assertFails("pacman-config", "with the test image's pin")


class ClosureInspectionTest(unittest.TestCase):
    """A set that carries the Apple default set's closure from a channel."""

    def test_runtime_may_change_a_closure_packages_files(self):
        with tempfile.TemporaryDirectory() as scratch:
            base = Path(scratch)
            signer = fixtures.Signer(base / "signer")
            try:
                contents = fixtures.default_contents()
                contents["yaru-icon-theme"] = {"usr/share/icons/Yaru/scalable/actions/go-next-symbolic.svg": b"<svg/>"}
                receipt = fixtures.make_set(base / "set", signer, versions={"yaru-icon-theme": "26.04-1"},
                                            contents=contents, names=[*fixtures.VERSIONS, "yaru-icon-theme"])
                candidates = base / "candidates"
                fixtures.import_set(base / "set", candidates, signer, receipt)
                root = base / "root"
                fixtures.make_root(root, candidates)
                (root / ".snapshots").chmod(0o750)
                SUBVOLUMES.clear()
                SUBVOLUMES.add(root / ".snapshots")
                (root / "usr/share/icons/Yaru/scalable/actions/go-next-symbolic.svg").write_bytes(b"<svg restyled/>")
                report = inspection.inspect(root, candidates, "edge", trust=signer.trust)
                self.assertEqual(report["checks"]["candidate-files"]["result"], "passed", report["checks"]["candidate-files"])
                self.assertEqual(report["checks"]["candidate-versions"]["result"], "passed")
                self.assertIn("of the 16 required packages", report["checks"]["candidate-files"]["detail"])
                (root / "usr/share/icons/Yaru/scalable/actions/go-next-symbolic.svg").unlink()
                local = next((root / "var/lib/pacman/local").glob("yaru-icon-theme-*"))
                (local / "desc").write_text((local / "desc").read_text().replace("26.04-1", "26.04-2"))
                report = inspection.inspect(root, candidates, "edge", trust=signer.trust)
                self.assertEqual(report["checks"]["candidate-versions"]["result"], "failed")
            finally:
                signer.close()
                for path in base.rglob("*"):
                    if path.is_dir() and not path.is_symlink():
                        path.chmod(0o700)


class RuntimeLayoutInspectionTest(unittest.TestCase):
    """Images built from each runtime layout the builder takes (fixtures.RUNTIME_LAYOUTS)."""

    EXPECTED = {
        "e1b0e5e9b": ("omarchy-aarch64-apple.packages",
                      "the runtime's aarch64-apple edge pacman.conf and the runtime's aarch64-apple mirror list"),
        "5397950a2": ("omarchy-apple-silicon.packages",
                      "the runtime's apple-silicon edge pacman.conf and the runtime's aarch64 mirror list"),
    }

    def test_each_runtime_layout_passes_inspection(self):
        with tempfile.TemporaryDirectory() as scratch:
            base = Path(scratch)
            signer = fixtures.Signer(base / "signer")
            try:
                for layout, (apple_list, pacman) in self.EXPECTED.items():
                    with self.subTest(layout=layout):
                        work = base / layout
                        receipt = fixtures.make_set(work / "set", signer, contents=fixtures.default_contents(layout))
                        candidates = work / "candidates"
                        fixtures.import_set(work / "set", candidates, signer, receipt)
                        summary = __import__("json").loads((candidates / "import.json").read_text())
                        root = work / "root"
                        fixtures.make_root(root, candidates, layout)
                        factory = work / "factory"
                        fixtures.make_factory(factory, root, summary)
                        SUBVOLUMES.clear()
                        SUBVOLUMES.add(root / ".snapshots")
                        report = inspection.inspect(root, candidates, "edge", factory, trust=signer.trust)
                        failed = {name: check for name, check in report["checks"].items() if check["result"] != "passed"}
                        self.assertEqual(report["result"], "passed", failed)
                        self.assertEqual(report["apple_package_list"], apple_list)
                        self.assertIn(pacman, report["checks"]["pacman-config"]["detail"])
                        # The plain aarch64 template is not what the image installs.
                        template = root / "usr/share/omarchy/default/pacman/aarch64/pacman-edge.conf"
                        (root / "etc/pacman.conf").write_bytes(
                            fixtures.test_image_pin.render(template.read_bytes(), fixtures.test_image_pin.pinned(summary)))
                        report = inspection.inspect(root, candidates, "edge", factory, trust=signer.trust)
                        self.assertEqual(report["checks"]["pacman-config"]["result"], "failed")
            finally:
                signer.close()
                for path in base.rglob("*"):
                    if path.is_dir() and not path.is_symlink():
                        path.chmod(0o700)


class ChannelImageInspectionTest(unittest.TestCase):
    """A public image built from an edge channel set (builder/channel_set.py)."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.base = Path(cls.tmp.name)
        cls.candidate = fixtures.Signer(cls.base / "candidate")
        cls.channel = fixtures.Signer(cls.base / "channel", "Omarchy fixture <pkgs@example.invalid>")
        cls.trust = fixtures.channel_trust(cls.base, cls.candidate, cls.channel)
        database, sha256 = fixtures.make_channel(cls.base / "edge", cls.channel)
        channel_set = fixtures.load("channel_set", "builder/channel_set.py")
        cls.set = cls.base / "set"
        cls.summary = channel_set.snapshot(database, sha256, "edge", cls.base / "edge/packages", cls.set, cls.trust)
        cls.good = cls.base / "root"
        fixtures.make_root(cls.good, cls.set, "e1b0e5e9b")

    @classmethod
    def tearDownClass(cls):
        for signer in (cls.candidate, cls.channel):
            signer.close()
        for path in cls.base.rglob("*"):
            if path.is_dir() and not path.is_symlink():
                path.chmod(0o700)
        cls.tmp.cleanup()

    def setUp(self):
        work = Path(tempfile.mkdtemp(dir=self.base))
        self.root = work / "root"
        shutil.copytree(self.good, self.root, symlinks=True)
        self.factory = work / "factory"
        fixtures.make_factory(self.factory, self.root, self.summary)
        SUBVOLUMES.clear()
        SUBVOLUMES.add(self.root / ".snapshots")

    def inspect(self):
        return inspection.inspect(self.root, self.set, "edge", self.factory, trust=self.trust)

    def assertFails(self, check, pattern):
        report = self.inspect()
        self.assertEqual(report["checks"][check]["result"], "failed", report["checks"][check])
        self.assertRegex(report["checks"][check]["detail"], pattern)

    def test_a_channel_image_passes_as_a_public_image(self):
        report = self.inspect()
        failed = {name: check for name, check in report["checks"].items() if check["result"] != "passed"}
        self.assertEqual(report["result"], "passed", failed)
        self.assertEqual(report["set_kind"], "channel")
        self.assertEqual(report["database_sha256"], self.summary["database_sha256"])
        self.assertEqual(report["image_target"]["image_profile"], "release")
        self.assertEqual(report["image_target"]["channel_db_sha256"], self.summary["database_sha256"])
        self.assertNotIn("candidate_set", report["image_target"])
        self.assertEqual(report["runtime_sources"], {"omarchy-mac": fixtures.SOURCE, "omarchy-mac-boot": fixtures.SOURCE})
        self.assertNotIn("test image pin", report["checks"]["pacman-config"]["detail"])
        self.assertEqual(report["installed_versions"]["omarchy-dev"], fixtures.CHANNEL_VERSIONS["omarchy"])
        # An edge image admits the edge-only Macs as well.
        self.assertEqual(len(report["supported_models"]), len(fixtures.MODELS))
        self.assertFalse({"lane-channel", "install-receipt"} & set(report["checks"]), "edge inspects as it always has")
        self.assertNotIn("install_receipt", report)

    def test_the_image_target_must_name_the_channel_set_as_a_public_image(self):
        target = self.root / "var/lib/omarchy/image/target"
        for text, pattern in ((fixtures.image_target(self.summary, "test"), "does not record the release profile"),
                              (fixtures.image_target(self.summary).replace(self.summary["database_sha256"], "0" * 64),
                               "records another channel set"),
                              (fixtures.image_target(self.summary) + "candidate_set=apple-test-fixture\n",
                               "names a candidate set")):
            with self.subTest(pattern=pattern):
                target.write_text(text)
                self.assertFails("image-target", pattern)

    def test_a_test_image_pin_fails_a_channel_image(self):
        conf = self.root / "etc/pacman.conf"
        conf.write_bytes(fixtures.test_image_pin.render(conf.read_bytes(), ["omarchy", "omarchy-settings"]))
        self.assertFails("pacman-config", "configuration$")

    def test_the_dev_runtime_must_provide_its_roles(self):
        desc = next((self.root / "var/lib/pacman/local").glob("omarchy-dev-*/desc"))
        desc.write_text(desc.read_text().replace("%PROVIDES%\nomarchy\n", ""))
        self.assertFails("installed-system", "packages-required-present")

    def test_the_factory_must_be_sealed_for_the_channel_set(self):
        fixtures.write(self.factory, "var/lib/omarchy/factory-sealed", "format=2\ncandidate_set=x\ncandidate_source_commit=y\n")
        self.assertFails("factory", "records another channel set")

    def test_an_edge_image_boots_aura_behind_m1n1_auroras_neo_stage1(self):
        report = self.inspect()
        self.assertEqual(report["installed_versions"]["aura"], fixtures.AURA_VERSION)
        self.assertIsNone(report["installed_versions"]["m1n1-aurora"], "the Stage 1 source is never installed")
        self.assertIn("Stage 2 from aura, the MacBook Neo's raw Stage 1 from m1n1-aurora",
                      report["checks"]["boot-loader"]["detail"])
        self.assertIn("m1n1-aurora", report["checks"]["refused-packages"]["detail"])
        self.assertNotIn("aura,", report["checks"]["refused-packages"]["detail"])
        stage2 = fixtures.aura_contents()["usr/lib/asahi-boot/m1n1.bin"]
        self.assertTrue((self.root / "boot/efi/m1n1/boot.bin").read_bytes().startswith(stage2))
        self.assertEqual((self.root / "boot/efi/aurora/stage1-j700.bin").read_bytes(),
                         fixtures.default_contents()["m1n1-aurora"]["usr/share/m1n1-aurora/stage1/m1n1-raw.bin"])

    def test_an_edge_image_with_aura_s_own_stage1_fails(self):
        # Edge new installs keep m1n1-aurora's Stage 1 until aura's is qualified on a Neo.
        (self.root / "boot/efi/aurora/stage1-j700.bin").write_bytes(
            fixtures.aura_contents()["usr/share/aura/stage1/aura-raw.bin"])
        self.assertFails("installed-boot-payloads", "J700 Stage 1 does not match the authenticated m1n1-aurora package")

    def test_an_edge_image_with_m1n1_aurora_installed_fails(self):
        fixtures.local_package(self.root, "m1n1-aurora", fixtures.VERSIONS["m1n1-aurora"], [])
        self.assertFails("refused-packages", "m1n1-aurora")
        self.assertFails("candidate-versions", "m1n1-aurora is installed, but the set carries it only for its raw Stage 1")

    def test_an_edge_image_with_m1n1_aurora_s_stage2_fails(self):
        (self.root / "usr/lib/asahi-boot/m1n1.bin").write_bytes(
            fixtures.default_contents()["m1n1-aurora"]["usr/lib/asahi-boot/m1n1.bin"])
        self.assertFails("installed-boot-payloads", "m1n1.bin is not aura's")

    def test_an_edge_set_must_carry_the_policys_boot_loader(self):
        imported = Path(tempfile.mkdtemp(dir=self.base)) / "set"
        shutil.copytree(self.set, imported)
        imported.chmod(0o755)
        summary = imported / "import.json"
        summary.chmod(0o644)
        value = json.loads(summary.read_text())
        value["boot_loader"] = {"stage2": "aura", "stage1": "aura"}
        summary.write_text(json.dumps(value))
        report = inspection.inspect(self.root, imported, "edge", self.factory, trust=self.trust)
        self.assertEqual(report["checks"]["boot-loader"]["result"], "failed")
        self.assertRegex(report["checks"]["boot-loader"]["detail"], "is not the policy's")


class StableChannelImageInspectionTest(unittest.TestCase):
    """A public image built from the stable channel set for v4.5.0: the clean runtime, the stable
    repositories and mirror, and nothing from edge or rc."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.base = Path(cls.tmp.name)
        cls.candidate = fixtures.Signer(cls.base / "candidate")
        cls.channel = fixtures.Signer(cls.base / "channel", "Omarchy fixture <pkgs@example.invalid>")
        cls.trust = fixtures.channel_trust(cls.base, cls.candidate, cls.channel)
        database, sha256 = fixtures.make_channel(cls.base / "stable", cls.channel, lane="stable")
        channel_set = fixtures.load("channel_set", "builder/channel_set.py")
        cls.set = cls.base / "set"
        cls.summary = channel_set.snapshot(database, sha256, "stable", cls.base / "stable/packages", cls.set, cls.trust,
                                           release_tag=fixtures.STABLE_RELEASE)
        cls.good = cls.base / "good"
        fixtures.make_root(cls.good, cls.set, "e1b0e5e9b", lane="stable")

    @classmethod
    def tearDownClass(cls):
        for signer in (cls.candidate, cls.channel):
            signer.close()
        for path in cls.base.rglob("*"):
            if path.is_dir() and not path.is_symlink():
                path.chmod(0o700)
        cls.tmp.cleanup()

    def setUp(self):
        work = Path(tempfile.mkdtemp(dir=self.base))
        self.root = work / "root"
        shutil.copytree(self.good, self.root, symlinks=True)
        self.factory = work / "factory"
        fixtures.make_factory(self.factory, self.root, self.summary)
        SUBVOLUMES.clear()
        SUBVOLUMES.add(self.root / ".snapshots")

    def inspect(self):
        return inspection.inspect(self.root, self.set, "stable", self.factory, trust=self.trust)

    def test_a_stable_image_passes_with_its_receipt(self):
        report = self.inspect()
        failed = {name: check for name, check in report["checks"].items() if check["result"] != "passed"}
        self.assertEqual(report["result"], "passed", failed)
        self.assertEqual(report["channel"], "stable")
        self.assertEqual(report["installed_versions"]["omarchy"], "4.5.0-1")
        receipt = report["install_receipt"]
        self.assertEqual((receipt["release_tag"], receipt["lane"], receipt["catalog_channel"], receipt["omarchy_image_ref"]),
                         ("v4.5.0", "stable", "stable", "v4.5.0"))
        self.assertEqual(receipt["image"], f"omarchy-mac-4.5.0-r1-2026.09.28-{fixtures.PACKAGE_SET_SHA256[:12]}")

    def test_a_receipt_with_an_rc_lane_name_is_refused_on_the_stable_lane(self):
        path = self.root / "var/lib/omarchy/install-receipt"
        path.write_text(path.read_text().replace("image=omarchy-mac-4.5.0-r1-", "image=omarchy-mac-4.5.0-rc-r1-"))
        report = self.inspect()
        self.assertEqual(report["result"], "failed")
        self.assertIn("names another image", report["checks"]["install-receipt"]["detail"])

    def test_another_lanes_or_rolling_mirror_is_refused(self):
        for server in ("https://arm-rc-mirror.omarchy.org/$arch/$repo", "https://ca.us.mirror.archlinuxarm.org/$arch/$repo"):
            with self.subTest(server):
                (self.root / "etc/pacman.d/mirrorlist").write_text(f"Server = {server}\n")
                report = self.inspect()
                self.assertEqual(report["checks"]["lane-channel"]["result"], "failed", report["checks"]["lane-channel"])
                self.assertIn("is not the stable Arch Linux ARM mirror", report["checks"]["lane-channel"]["detail"])

    def test_stable_boots_aura_behind_m1n1_auroras_neo_stage1(self):
        report = self.inspect()
        self.assertEqual(report["installed_versions"]["aura"], fixtures.AURA_VERSION)
        self.assertIsNone(report["installed_versions"]["m1n1-aurora"])
        self.assertIn("Stage 2 from aura, the MacBook Neo's raw Stage 1 from m1n1-aurora",
                      report["checks"]["boot-loader"]["detail"])


class RcChannelImageInspectionTest(unittest.TestCase):
    """A public image built from an rc channel set for v4.5.0-rc2: the clean runtime, the rc
    repositories and nothing from edge, and the install receipt that names the release."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.base = Path(cls.tmp.name)
        cls.candidate = fixtures.Signer(cls.base / "candidate")
        cls.channel = fixtures.Signer(cls.base / "channel", "Omarchy fixture <pkgs@example.invalid>")
        cls.trust = fixtures.channel_trust(cls.base, cls.candidate, cls.channel)
        database, sha256 = fixtures.make_channel(cls.base / "rc", cls.channel, lane="rc")
        channel_set = fixtures.load("channel_set", "builder/channel_set.py")
        cls.set = cls.base / "set"
        cls.summary = channel_set.snapshot(database, sha256, "rc", cls.base / "rc/packages", cls.set, cls.trust,
                                           release_tag=fixtures.RC_RELEASE)
        cls.good = cls.base / "good"
        fixtures.make_root(cls.good, cls.set, "e1b0e5e9b", lane="rc")

    @classmethod
    def tearDownClass(cls):
        for signer in (cls.candidate, cls.channel):
            signer.close()
        for path in cls.base.rglob("*"):
            if path.is_dir() and not path.is_symlink():
                path.chmod(0o700)
        cls.tmp.cleanup()

    def setUp(self):
        work = Path(tempfile.mkdtemp(dir=self.base))
        self.root = work / "root"
        shutil.copytree(self.good, self.root, symlinks=True)
        self.factory = work / "factory"
        fixtures.make_factory(self.factory, self.root, self.summary)
        SUBVOLUMES.clear()
        SUBVOLUMES.add(self.root / ".snapshots")

    def inspect(self):
        return inspection.inspect(self.root, self.set, "rc", self.factory, trust=self.trust)

    def assertFails(self, check, pattern):
        report = self.inspect()
        self.assertEqual(report["checks"][check]["result"], "failed", report["checks"][check])
        self.assertRegex(report["checks"][check]["detail"], pattern)

    def receipt(self, **changes):
        text = fixtures.install_receipt()
        for key, value in changes.items():
            text = "".join(f"{key}={value}\n" if line.startswith(f"{key}=") else f"{line}\n"
                           for line in text.splitlines())
        for root in (self.root, self.factory):
            fixtures.write(root, "var/lib/omarchy/install-receipt", text)

    def test_an_rc_image_passes_with_its_receipt(self):
        report = self.inspect()
        failed = {name: check for name, check in report["checks"].items() if check["result"] != "passed"}
        self.assertEqual(report["result"], "passed", failed)
        self.assertEqual(report["channel"], "rc")
        self.assertEqual(report["installed_versions"]["omarchy"], "4.5.0rc2-1")
        self.assertNotIn("omarchy-dev", report["installed_versions"])
        receipt = report["install_receipt"]
        self.assertEqual((receipt["release_tag"], receipt["mac_revision"], receipt["lane"], receipt["catalog_channel"]),
                         ("v4.5.0-rc2", "1", "rc", "rc"))
        self.assertEqual((receipt["omarchy_mirror"], receipt["omarchy_runtime_package"],
                          receipt["omarchy_settings_package"], receipt["omarchy_image_ref"]),
                         ("rc", "omarchy", "omarchy-settings", "v4.5.0-rc2"))
        self.assertEqual(receipt["image"], f"omarchy-mac-4.5.0-rc2-r1-2026.09.28-{fixtures.PACKAGE_SET_SHA256[:12]}")
        self.assertIn("rc", report["checks"]["lane-channel"]["detail"])

    def test_the_receipt_is_required_and_root_owned(self):
        (self.root / "var/lib/omarchy/install-receipt").unlink()
        self.assertFails("install-receipt", "carries no install receipt")
        self.receipt()
        (self.root / "var/lib/omarchy/install-receipt").chmod(0o666)
        self.assertFails("install-receipt", "is not mode 644")

    def test_the_receipt_must_name_this_lane_its_contract_and_its_build(self):
        for changes, pattern in (({"lane": "edge"}, "is not for the rc lane"),
                                 ({"catalog_channel": "stable"}, "is not for the rc lane"),
                                 ({"release_tag": "v4.5.0-rc3"}, "does not name the rc lane's install contract"),
                                 ({"release_tag": "v4.5"}, "v4.5 is not an rc release tag"),
                                 ({"omarchy_runtime_package": "omarchy-dev"}, "does not name the rc lane's install contract"),
                                 ({"omarchy_image_ref": "rc"}, "does not name the rc lane's install contract"),
                                 ({"mac_revision": "0"}, "names no Mac revision"),
                                 ({"package_set_sha256": "0" * 64}, "package_set_sha256 is not the image target's"),
                                 ({"image": "omarchy-mac-4.5.0-rc2-r2-2026.09.28-" + fixtures.PACKAGE_SET_SHA256[:12]},
                                  "names another image"),
                                 ({"format": "2"}, "is not format 1")):
            with self.subTest(changes=changes):
                self.receipt(**changes)
                self.assertFails("install-receipt", pattern)
        self.receipt()
        fixtures.write(self.root, "var/lib/omarchy/install-receipt", fixtures.install_receipt() + "extra=1\n")
        self.assertFails("install-receipt", "is not format 1")

    def test_a_final_tag_on_the_rc_lane_names_its_image_with_a_bare_rc(self):
        final = {"release_tag": "v4.5.0", "omarchy_image_ref": "v4.5.0"}
        self.receipt(**final, image="omarchy-mac-4.5.0-rc-r1-2026.09.28-" + fixtures.PACKAGE_SET_SHA256[:12])
        self.assertEqual(self.inspect()["checks"]["install-receipt"]["result"], "passed")
        self.receipt(**final, image="omarchy-mac-4.5.0-r1-2026.09.28-" + fixtures.PACKAGE_SET_SHA256[:12])
        self.assertFails("install-receipt", "names another image")

    def test_the_factory_keeps_the_images_receipt(self):
        fixtures.write(self.factory, "var/lib/omarchy/install-receipt", fixtures.install_receipt(revision="2"))
        self.assertFails("install-receipt", "@factory's install receipt is not the image's")

    def test_nothing_comes_from_edge(self):
        for path in (self.root / "etc/pacman.conf",
                     self.root / "usr/share/omarchy/default/pacman/aarch64-apple/pacman-rc.conf"):
            path.write_text(path.read_text().replace("pkgs.omarchy.org/rc/", "pkgs.omarchy.org/edge/"))
        self.assertFails("lane-channel", "/etc/pacman.conf names edge: https://pkgs.omarchy.org/edge/")

    def test_an_edge_mirror_is_refused(self):
        for path in (self.root / "etc/pacman.d/mirrorlist",
                     self.root / "usr/share/omarchy/default/pacman/aarch64-apple/mirrorlist-rc"):
            path.write_text("Server = https://arm-mirror.omarchy.org/$arch/$repo\n")
        self.assertFails("lane-channel", "/etc/pacman.d/mirrorlist names edge")

    def test_the_runtime_must_ship_the_apple_rc_configuration(self):
        # Like omarchy-settings 4.5.0rc2: Apple templates for edge only, the plain aarch64 ones for rc.
        apple = self.root / "usr/share/omarchy/default/pacman/aarch64-apple"
        (apple / "pacman-rc.conf").unlink()
        (apple / "mirrorlist-rc").unlink()
        self.assertFails("lane-channel", "the runtime ships no Apple rc pacman configuration")

    def test_edges_runtime_installed_on_rc_is_refused(self):
        fixtures.local_package(self.root, "omarchy-dev", "4.0.0.r7195.g3ac4365-1", [], ("omarchy",))
        self.assertFails("lane-channel", "the rc image installs edge's omarchy-dev")
        self.assertFails("installed-system", "packages-no-legacy")

    def test_rc_boots_aura_behind_m1n1_auroras_neo_stage1(self):
        report = self.inspect()
        self.assertEqual(report["installed_versions"]["aura"], fixtures.AURA_VERSION)
        self.assertIsNone(report["installed_versions"]["m1n1-aurora"])
        self.assertIn("Stage 2 from aura, the MacBook Neo's raw Stage 1 from m1n1-aurora",
                      report["checks"]["boot-loader"]["detail"])

    def test_retired_asahi_alarm_is_stripped_only_when_omarchy_mac_carries_the_drop_helper(self):
        # Without usr/bin/omarchy-mac-drop-asahi-alarm in the set's omarchy-mac, a template
        # still naming [asahi-alarm] cannot pass with [asahi-alarm] stripped from /etc/pacman.conf.
        template = self.root / "usr/share/omarchy/default/pacman/aarch64-apple/pacman-rc.conf"
        clean = template.read_text()
        with_asahi = clean.replace(
            "[core]\n",
            "[asahi-alarm]\nServer = https://github.com/asahi-alarm/asahi-alarm/releases/download/aarch64\n\n[core]\n",
        )
        template.write_text(with_asahi)
        self.assertFails("pacman-config", "aarch64-apple rc configuration$")

        # Even planting an untracked helper file in the root is refused unless omarchy-mac's
        # authenticated archive carries it.
        fixtures.write(self.root, "usr/bin/omarchy-mac-drop-asahi-alarm", "#!/bin/bash\n", 0o755)
        self.assertFails("pacman-config", "aarch64-apple rc configuration$")

        # With omarchy-mac carrying an executable usr/bin/omarchy-mac-drop-asahi-alarm,
        # /etc/pacman.conf must match the 4.6.0-rc2 template with [asahi-alarm] stripped.
        work = Path(tempfile.mkdtemp(dir=self.base))
        contents = fixtures.channel_contents()
        contents["omarchy-mac"]["usr/bin/omarchy-mac-drop-asahi-alarm"] = b"#!/bin/bash\n"
        contents["omarchy-settings"]["usr/share/omarchy/default/pacman/aarch64-apple/pacman-rc.conf"] = (
            with_asahi.encode()
        )
        versions = {
            "omarchy": "4.6.0rc2-1",
            "omarchy-settings": "4.6.0rc2-1",
            "linux-aurora": "7.3.0.aurora2-2",
            "linux-aurora-headers": "7.3.0.aurora2-2",
        }
        database, sha256 = fixtures.make_channel(work / "rc", self.channel, lane="rc",
                                                 versions=versions, contents=contents)
        channel_set = fixtures.load("channel_set", "builder/channel_set.py")
        drop_set = work / "set"
        drop_summary = channel_set.snapshot(database, sha256, "rc", work / "rc/packages", drop_set, self.trust,
                                            release_tag="v4.6.0-rc2")
        drop_root = work / "root"
        fixtures.make_root(drop_root, drop_set, "e1b0e5e9b", lane="rc")
        fixtures.write(drop_root, "var/lib/omarchy/install-receipt", fixtures.install_receipt("rc", "v4.6.0-rc2"))
        # Restore the template extracted from the signed omarchy-settings archive (make_root overwrites it).
        archive_template = (
            fixtures.subprocess.check_output(
                ["bsdtar", "-xOf", str(drop_set / next(p["filename"] for p in drop_summary["packages"]
                                                       if p["name"] == "omarchy-settings")),
                 "usr/share/omarchy/default/pacman/aarch64-apple/pacman-rc.conf"]
            )
        )
        (drop_root / "usr/share/omarchy/default/pacman/aarch64-apple/pacman-rc.conf").write_bytes(archive_template)
        drop_factory = work / "factory"
        fixtures.make_factory(drop_factory, drop_root, drop_summary)
        SUBVOLUMES.add(drop_root / ".snapshots")
        report = inspection.inspect(drop_root, drop_set, "rc", drop_factory, trust=self.trust)
        self.assertEqual(report["checks"]["pacman-config"]["result"], "passed", report["checks"]["pacman-config"])
        self.assertIn("retired [asahi-alarm] stripped", report["checks"]["pacman-config"]["detail"])
        self.assertEqual(report["result"], "passed",
                         {k: v for k, v in report["checks"].items() if v["result"] != "passed"})
        # A non-executable helper in the root does not qualify to strip [asahi-alarm].
        (drop_root / "usr/bin/omarchy-mac-drop-asahi-alarm").chmod(0o644)
        nonexec = inspection.inspect(drop_root, drop_set, "rc", drop_factory, trust=self.trust)
        self.assertEqual(nonexec["checks"]["pacman-config"]["result"], "failed")
        (drop_root / "usr/bin/omarchy-mac-drop-asahi-alarm").chmod(0o755)
        # Leaving [asahi-alarm] unstripped in /etc/pacman.conf fails both pacman-config and installed-system.
        (drop_root / "etc/pacman.conf").write_text(with_asahi)
        bad = inspection.inspect(drop_root, drop_set, "rc", drop_factory, trust=self.trust)
        self.assertEqual(bad["checks"]["pacman-config"]["result"], "failed")
        self.assertIn("without retired [asahi-alarm]", bad["checks"]["pacman-config"]["detail"])
        self.assertEqual(bad["checks"]["installed-system"]["result"], "failed")


class TestImagePinTest(unittest.TestCase):
    TEMPLATE = b"# pacman\n\n[options]\nArchitecture = auto\n\n[core]\nInclude = /etc/pacman.d/mirrorlist\n"

    def summary(self, candidate_only=True):
        return {"candidate_only": candidate_only, "packages": [
            {"name": "omarchy", "origin": "commit"}, {"name": "omarchy-settings", "origin": "commit"},
            {"name": "omarchy-mac", "origin": "commit"}, {"name": "omarchy-mac-boot", "origin": "channel " + "b" * 40},
            {"name": "linux-aurora", "origin": "channel"}, {"name": "uboot-aurora", "origin": "pull-request"},
            {"name": "hyprland", "origin": "channel"}]}

    def test_pins_only_what_the_source_commit_built(self):
        pin = fixtures.test_image_pin
        names = pin.pinned(self.summary())
        self.assertEqual(names, ["omarchy", "omarchy-mac", "omarchy-settings"])
        rendered = pin.render(self.TEMPLATE, names).decode()
        self.assertEqual(rendered, "# pacman\n\n[options]\n" + pin.MARK + "\n" + pin.REASON
                         + "\nIgnorePkg = omarchy omarchy-mac omarchy-settings\nArchitecture = auto\n\n[core]\n"
                         "Include = /etc/pacman.d/mirrorlist\n")

    def test_no_pin_outside_a_test_set(self):
        pin = fixtures.test_image_pin
        self.assertEqual(pin.pinned(self.summary(candidate_only=False)), [])
        self.assertEqual(pin.render(self.TEMPLATE, []), self.TEMPLATE)

    def test_drop_repository_removes_only_that_section(self):
        pin = fixtures.test_image_pin
        with_asahi = (
            b"[options]\nArchitecture = auto\n\n"
            b"[omarchy]\nServer = https://pkgs.omarchy.org/rc/$arch\n\n"
            b"[asahi-alarm]\nServer = https://github.com/asahi-alarm/asahi-alarm/releases/download/aarch64\n\n"
            b"[core]\nInclude = /etc/pacman.d/mirrorlist\n"
        )
        expected = (
            b"[options]\nArchitecture = auto\n\n"
            b"[omarchy]\nServer = https://pkgs.omarchy.org/rc/$arch\n\n"
            b"[core]\nInclude = /etc/pacman.d/mirrorlist\n"
        )
        self.assertEqual(pin.drop_repository(with_asahi, "asahi-alarm"), expected)
        self.assertEqual(pin.drop_repository(expected, "asahi-alarm"), expected)
        self.assertEqual(pin.render(with_asahi, [], ("asahi-alarm",)), expected)
        with self.assertRaisesRegex(ValueError, "refusing to drop"):
            pin.drop_repository(with_asahi, "options")

    def test_template_needs_one_options_section(self):
        with self.assertRaisesRegex(ValueError, "options"):
            fixtures.test_image_pin.render(b"[core]\n", ["omarchy"])



class DeviceTreeCoverageTest(unittest.TestCase):
    """Device trees are per board: the trust policy names one for every Mac the
    catalogs may offer (every board qualified for a channel in
    scripts/supported-models.json) and none beyond them. A board joins both
    together, so the image can never admit a Mac its kernel cannot describe, or
    carry a tree no catalog offers. A rung's own bucket holds the trees of the
    boards that have qualified that far and no further, which the tighter
    channels never offer."""

    def test_every_supported_mac_has_exactly_one_policy_device_tree(self):
        macs = json.loads(
            (fixtures.ROOT.parent / "scripts/supported-models.json").read_text()
        )["macs"]

        def at(*levels):
            return {
                identifier.removeprefix("apple,")
                for identifier, record in macs.items()
                if record.get("qualified") in levels
            }

        boards = at("edge", "rc", "stable")
        for key, level in (("rc_device_trees", "rc"), ("edge_device_trees", "edge")):
            bucket = {tree.split("-", 1)[1] for tree in fixtures.POLICY.get(key, [])}
            self.assertEqual(
                sorted(bucket - at(level)), [], f"a {level}-only device tree for another Mac"
            )
        every = (
            fixtures.POLICY["device_trees"]
            + fixtures.POLICY.get("rc_device_trees", [])
            + fixtures.POLICY.get("edge_device_trees", [])
        )
        trees = {}
        for tree in every:
            found = re.fullmatch(r"t([0-9a-f]{4})-([jk][0-9]+[a-z]*)", tree)
            self.assertIsNotNone(found, f"{tree} is not t<chip>-<board>")
            self.assertNotIn(found[2], trees, f"{found[2]} has two device trees")
            trees[found[2]] = tree
        self.assertEqual(sorted(set(trees) - boards), [], "device trees for Macs no catalog offers")
        self.assertEqual(sorted(boards - set(trees)), [], "supported Macs without a device tree")


if __name__ == "__main__":
    unittest.main()
