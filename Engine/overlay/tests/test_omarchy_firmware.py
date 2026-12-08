# SPDX-License-Identifier: MIT
from dataclasses import dataclass
from pathlib import Path
import re
import sys
from types import SimpleNamespace
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from omarchy_firmware import (  # noqa: E402
    FirmwareRequirementError, available_ipsws, default_ipsw, require_available, stub_size)

PATCH = Path(__file__).resolve().parents[2] / "patches/0001-omarchy-engine-runtime.patch"
GB = 1000**3
STUB_SIZE = int(2.5 * GB)
STUB_SIZE_MACOS26 = 6 * GB


# Upstream util.split_ver and main.IPSW at the locked asahi-installer commit.
def split_ver(s):
    parts = re.split(r"[-,. ]", s)
    parts2 = []
    for i in parts:
        try:
            parts2.append(int(i))
        except ValueError:
            parts2.append(i)
    if len(parts2) > 3 and parts2[-2] == "beta":
        parts2[-3] -= 1
        parts2[-2] = 99
    return tuple(parts2)


@dataclass
class IPSW:
    version: str
    min_macos: str
    min_iboot: str
    min_sfr: str
    expert_only: bool
    devices: list
    url: str


def patched_ipsws():
    """The entries the downstream patch puts before upstream's, as shipped."""
    added = []
    for line in PATCH.read_text().split("diff --git a/src/main.py")[1].splitlines():
        if line.startswith("+    IPSW(") or (added and not added[-1].endswith("),")):
            if line.startswith("+"):
                added.append(line[1:].strip())
    source = "[" + " ".join(added) + "]"
    return eval(source, {"IPSW": IPSW})  # noqa: S307 - the repository's own patch


UPSTREAM_IPSWS = [
    IPSW("12.3.1", "12.1", "iBoot-7459.101.3", "21.5.258.0.0,0", False, None, "12.3.1"),
    IPSW("12.3", "12.1", "iBoot-7459.101.2", "21.5.230.0.0,0", False, None, "12.3"),
    IPSW("13.5", "13.0", "iBoot-8422.141.2", "22.7.74.0.0,0", False, None, "13.5"),
    IPSW("14.8.3", "14.6", "iBoot-10151.140.19", "23.10.220.0.0,0", False,
         ["j433ap", "j434ap", "j504ap", "j613ap", "j615ap", "j514sap", "j514cap",
          "j514map", "j516sap", "j516cap", "j516map"], "14.8.3"),
]
IPSW_VERSIONS = patched_ipsws() + UPSTREAM_IPSWS


def patched_rows(pattern):
    """The rows the downstream patch adds to a table, as shipped."""
    main = PATCH.read_text().split("diff --git a/src/main.py")[1].split("diff --git")[0]
    return {match[1]: match[2] for match in re.finditer(pattern, main, re.MULTILINE)}


PATCHED_CHIPS = {int(chip, 16): version for chip, version in
                 patched_rows(r'^\+    (0x[0-9a-f]{4}): "([0-9.]+)",').items()}
PATCHED_DEVICES = patched_rows(r'^\+    "([jk][0-9]+[a-z]*ap)": +Device\("([0-9.]+)", False\),')
M4_CHIPS = {0x8132, 0x6040, 0x6041}
M4_BOARDS = ["j604ap", "j623ap", "j624ap", "j713ap", "j715ap", "j773gap",
             "j614sap", "j614cap", "j616sap", "j616cap", "j773sap", "j575cap"]
CHIP_MIN_VER = {0x8103: "11.0", 0x8112: "12.4", 0x8122: "14.8.3", 0x8140: "26.6"}
DEVICE_MIN = {"j313ap": "11.0", "j413ap": "12.4", "j613ap": "14.8.3",
              "j615ap": "14.8.3", "j700ap": "26.6", **{board: PATCHED_DEVICES.get(board) for board in M4_BOARDS}}
DEVICE_MIN["j815ap"] = PATCHED_DEVICES.get("j815ap")
DEVICE_MIN["j714sap"] = PATCHED_DEVICES.get("j714sap")
CHIP_MIN_VER.update({chip: PATCHED_CHIPS.get(chip) for chip in M4_CHIPS | {0x8142, 0x6050}})
ON_26_5_1 = dict(sys_firmware="mBoot-18000.120.36", macos_ver="26.5.1",
                 sfr_full_ver="25.6.80.0.0,0")
TODAY = ["13.5", "14.8.3", "26.6"]
ON_26_6_2 = dict(sys_firmware="mBoot-18000.161.10", macos_ver="26.6.2",
                 sfr_full_ver="25.7.83.0.0,0")
ON_27_2 = dict(sys_firmware="mBoot-20457.41.3", macos_ver="27.2",
               sfr_full_ver="26.2.123.0.0,0")


def mac(device_class, chip_id, **versions):
    sysinfo = SimpleNamespace(device_class=device_class, chip_id=chip_id,
                              **{**ON_26_6_2, **versions})
    return sysinfo, SimpleNamespace(min_ver=DEVICE_MIN[device_class])


def metadata(supported_fw):
    return {"os_list": [{"omarchy_target": "apple-silicon-full-os",
                         "supported_fw": supported_fw}]}


def choose(sysinfo, device, supported_fw):
    ipsw = default_ipsw(IPSW_VERSIONS, CHIP_MIN_VER, sysinfo, device,
                        metadata(supported_fw), split_ver)
    size = stub_size(IPSW_VERSIONS, CHIP_MIN_VER, sysinfo, device,
                     metadata(supported_fw), split_ver,
                     default_size=STUB_SIZE, macos26_size=STUB_SIZE_MACOS26)
    return (ipsw.version if ipsw else None), size


class PatchedFirmwareTableTests(unittest.TestCase):
    def test_the_airs_26_6_2_entry_follows_the_neos_26_6_entry(self):
        neo, j815, air = IPSW_VERSIONS[:3]
        self.assertEqual((j815.version, j815.devices), ("26.5.1", ["j815ap"]))
        self.assertEqual((neo.version, neo.devices), ("26.6", ["j700ap"]))
        self.assertEqual(air, IPSW(
            "26.6.2", "26.0", "mBoot-18000.161.10", "25.7.83.0.0,0", False,
            ["j613ap", "j615ap", "j700ap"] + M4_BOARDS + ["j815ap"],
            "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-75212/"
            "A2A24B94-1FC1-45A3-93F7-C51B02AF1F4D/UniversalMac_26.6.2_25G83_Restore.ipsw"))

    def test_the_patch_sizes_the_stub_and_chooses_firmware_here(self):
        main = PATCH.read_text().split("diff --git a/src/main.py")[1]
        main = main.split("diff --git")[0]
        self.assertIn("+        minver, avail = omarchy_firmware.available_ipsws(", main)
        self.assertIn("+                stub_size=omarchy_firmware.stub_size(", main)
        self.assertIn("+        if self.engine_runtime:\n"
                      "+            omarchy_firmware.require_available(minver, avail, split_ver)\n", main)
        self.assertNotIn("+                stub_size=(STUB_SIZE_MACOS26", main)


class M4FirmwareTableTests(unittest.TestCase):
    def test_the_patch_admits_the_m4_family_by_chip_and_each_board_by_its_own_row(self):
        self.assertEqual({chip: PATCHED_CHIPS.get(chip) for chip in M4_CHIPS},
                         {0x8132: "26.6", 0x6040: "26.6", 0x6041: "26.6"})
        self.assertEqual({board: PATCHED_DEVICES.get(board) for board in M4_BOARDS},
                         dict.fromkeys(M4_BOARDS, "26.6.2"))

    def test_every_m4_board_installs_only_the_26_6_2_stub(self):
        offered = ["13.5", "14.8.3", "26.6", "26.6.2"]
        for board in M4_BOARDS:
            for chip in M4_CHIPS:
                with self.subTest(board=board, chip=hex(chip)):
                    sysinfo, device = mac(board, chip)
                    self.assertEqual(choose(sysinfo, device, offered), ("26.6.2", STUB_SIZE_MACOS26))

    def test_an_m4_whose_payload_offers_no_26_6_2_gets_no_firmware(self):
        sysinfo, device = mac("j713ap", 0x8132)
        self.assertIsNone(choose(sysinfo, device, TODAY + ["26.6"])[0])

    def test_an_m4_whose_system_firmware_predates_26_6_2_cannot_take_it(self):
        sysinfo, device = mac("j616sap", 0x6040, sys_firmware="mBoot-18000.161.9",
                              macos_ver="26.6", sfr_full_ver="25.7.72.0.0,0")
        self.assertIsNone(choose(sysinfo, device, ["26.6.2"])[0])


class M5AirFirmwareTableTests(unittest.TestCase):
    """The J815 (M5 MacBook Air 15-inch, T8142): its own 26.5.1 entry for a Mac kept
    on 26.5.1 system firmware, and the 26.6.2 entry once its firmware allows it."""

    def test_the_patch_admits_t8142_and_the_j815_on_26_5_1(self):
        self.assertEqual(PATCHED_CHIPS.get(0x8142), "26.5.1")
        self.assertEqual(PATCHED_DEVICES.get("j815ap"), "26.5.1")
        entry = next(ipsw for ipsw in IPSW_VERSIONS if ipsw.version == "26.5.1")
        self.assertEqual((entry.min_iboot, entry.min_sfr, entry.devices),
                         ("mBoot-18000.120.36", "25.6.80.0.0,0", ["j815ap"]))

    def test_a_j815_on_26_5_1_takes_the_26_5_1_stub(self):
        sysinfo, device = mac("j815ap", 0x8142, **ON_26_5_1)
        self.assertEqual(choose(sysinfo, device, TODAY + ["26.5.1", "26.6.2"]),
                         ("26.5.1", STUB_SIZE_MACOS26))

    def test_a_j815_on_26_6_2_takes_the_26_6_2_stub(self):
        sysinfo, device = mac("j815ap", 0x8142)
        self.assertEqual(choose(sysinfo, device, TODAY + ["26.5.1", "26.6.2"])[0], "26.6.2")

    def test_a_payload_without_26_5_1_offers_a_26_5_1_j815_nothing(self):
        sysinfo, device = mac("j815ap", 0x8142, **ON_26_5_1)
        self.assertIsNone(choose(sysinfo, device, TODAY + ["26.6.2"])[0])

    def test_no_other_mac_takes_the_26_5_1_stub(self):
        for board, chip in (("j713ap", 0x8132), ("j616sap", 0x6040), ("j613ap", 0x8122)):
            with self.subTest(board):
                sysinfo, device = mac(board, chip, **ON_26_5_1)
                self.assertIsNone(choose(sysinfo, device, ["26.5.1"])[0])


class M5ProFirmwareTableTests(unittest.TestCase):
    """The J714s (MacBook Pro 14-inch, M5 Pro, T6050) installs on macOS 27.2."""

    def test_the_patch_admits_t6050_and_the_j714s_on_27_2(self):
        self.assertEqual(PATCHED_CHIPS.get(0x6050), "27.2")
        self.assertEqual(PATCHED_DEVICES.get("j714sap"), "27.2")
        entry = next(
            ipsw for ipsw in IPSW_VERSIONS
            if ipsw.version == "27.2" and "j714sap" in (ipsw.devices or ())
        )
        self.assertEqual((entry.min_macos, entry.min_iboot, entry.min_sfr),
                         ("27.2", "mBoot-20457.41.3", "26.2.123.0.0,0"))
        self.assertIn("j714sap", entry.devices)

    def test_a_j714s_on_27_2_takes_the_27_2_stub_and_larger_size(self):
        sysinfo, device = mac("j714sap", 0x6050, **ON_27_2)
        self.assertEqual(choose(sysinfo, device, TODAY + ["26.6.2", "27.2"]),
                         ("27.2", STUB_SIZE_MACOS26))

    def test_a_j714s_on_older_firmware_cannot_take_27_2(self):
        sysinfo, device = mac("j714sap", 0x6050)
        self.assertIsNone(choose(sysinfo, device, ["27.2"])[0])

    def test_a_payload_without_27_2_offers_a_j714s_nothing(self):
        sysinfo, device = mac("j714sap", 0x6050, **ON_27_2)
        self.assertIsNone(choose(sysinfo, device, TODAY + ["26.6.2"])[0])

    def test_no_other_mac_takes_the_27_2_stub(self):
        for board, chip in (("j713ap", 0x8132), ("j616cap", 0x6041), ("j815ap", 0x8142)):
            with self.subTest(board):
                sysinfo, device = mac(board, chip, **ON_27_2)
                self.assertIsNone(choose(sysinfo, device, ["27.2"])[0])


class DefaultFirmwareTests(unittest.TestCase):
    def test_an_air_offered_only_26_6_2_takes_it_and_the_larger_stub(self):
        for device_class in ("j613ap", "j615ap"):
            sysinfo, device = mac(device_class, 0x8122)
            self.assertEqual(choose(sysinfo, device, ["26.6.2"]),
                             ("26.6.2", STUB_SIZE_MACOS26))

    def test_an_air_with_todays_metadata_keeps_14_8_3_and_the_small_stub(self):
        for device_class in ("j613ap", "j615ap"):
            sysinfo, device = mac(device_class, 0x8122)
            self.assertEqual(choose(sysinfo, device, TODAY), ("14.8.3", STUB_SIZE))

    def test_listing_26_6_2_beside_14_8_3_does_not_make_it_the_default(self):
        sysinfo, device = mac("j613ap", 0x8122)
        self.assertEqual(choose(sysinfo, device, ["14.8.3", "26.6.2"]),
                         ("14.8.3", STUB_SIZE))

    def test_an_air_whose_firmware_predates_26_6_2_cannot_take_it(self):
        sysinfo, device = mac("j613ap", 0x8122, sys_firmware="iBoot-11881.140.96",
                              macos_ver="15.6", sfr_full_ver="24.6.69.0.0,0")
        self.assertEqual(choose(sysinfo, device, ["26.6.2"]), (None, STUB_SIZE))

    def test_m1_and_m2_are_unchanged(self):
        for device_class, chip_id in (("j313ap", 0x8103), ("j413ap", 0x8112)):
            sysinfo, device = mac(device_class, chip_id)
            self.assertEqual(choose(sysinfo, device, TODAY), ("13.5", STUB_SIZE))
            # 26.6.2 is not theirs, so offering it alone changes nothing.
            self.assertEqual(choose(sysinfo, device, ["26.6.2"]), (None, STUB_SIZE))

    def test_the_neo_is_unchanged(self):
        sysinfo, device = mac("j700ap", 0x8140)
        self.assertEqual(choose(sysinfo, device, TODAY), ("26.6", STUB_SIZE_MACOS26))
        # Its chip alone sizes the stub, as with the bundled 13.5/14.8.3 list.
        self.assertEqual(choose(sysinfo, device, ["13.5", "14.8.3"]),
                         (None, STUB_SIZE_MACOS26))

    def test_neo_26_6_2_selects_verified_25g83_and_keeps_legacy_available(self):
        sysinfo, device = mac("j700ap", 0x8140)
        selected = default_ipsw(
            IPSW_VERSIONS, CHIP_MIN_VER, sysinfo, device,
            metadata(["26.6", "26.6.2"]), split_ver)
        self.assertEqual(selected.version, "26.6.2")
        self.assertTrue(selected.url.endswith("UniversalMac_26.6.2_25G83_Restore.ipsw"))
        self.assertEqual(choose(sysinfo, device, ["26.6.2"]),
                         ("26.6.2", STUB_SIZE_MACOS26))
        self.assertEqual(choose(sysinfo, device, ["26.6"]),
                         ("26.6", STUB_SIZE_MACOS26))

    def test_an_unreadable_sfr_version_keeps_the_size_the_mac_had(self):
        sysinfo, device = mac("j613ap", 0x8122, sfr_full_ver=None)
        size = stub_size(IPSW_VERSIONS, CHIP_MIN_VER, sysinfo, device,
                         metadata(["26.6.2"]), split_ver,
                         default_size=STUB_SIZE, macos26_size=STUB_SIZE_MACOS26)
        self.assertEqual(size, STUB_SIZE)

    def test_metadata_without_one_omarchy_target_offers_every_version(self):
        sysinfo, device = mac("j613ap", 0x8122)
        ipsw = default_ipsw(IPSW_VERSIONS, CHIP_MIN_VER, sysinfo, device,
                            {"os_list": []}, split_ver)
        self.assertEqual(ipsw.version, "14.8.3")

    def test_avail_keeps_table_order_for_the_last_element_pick(self):
        sysinfo, device = mac("j613ap", 0x8122)
        minver, avail = available_ipsws(IPSW_VERSIONS, CHIP_MIN_VER, sysinfo, device,
                                        None, False, split_ver)
        self.assertEqual([i.version for i in avail], ["26.6.2", "14.8.3"])
        self.assertEqual(minver, avail)


def require(sysinfo, device, supported_fw):
    minver, avail = available_ipsws(IPSW_VERSIONS, CHIP_MIN_VER, sysinfo, device,
                                    supported_fw, False, split_ver)
    require_available(minver, avail, split_ver)


class FirmwareRequirementTests(unittest.TestCase):
    # The edge image of 2026-10-19 offers every Mac 13.5, 14.8.3 and 26.6.2.
    EDGE = ["13.5", "14.8.3", "26.6.2"]

    def test_a_neo_on_macos_26_6_must_update_to_26_6_2(self):
        # Seen on a MacBook Neo on 25G72: upstream printed and exited 1.
        sysinfo, device = mac("j700ap", 0x8140, sys_firmware="mBoot-18000.161.9",
                              macos_ver="26.6", sfr_full_ver="25.7.72.0.0,0")
        with self.assertRaises(FirmwareRequirementError) as raised:
            require(sysinfo, device, self.EDGE)
        self.assertEqual(str(raised.exception), "system firmware is older than macOS 26.6.2")

    def test_the_neo_on_26_6_2_or_later_passes(self):
        for firmware, macos in (("mBoot-18000.161.10", "26.6.2"), ("mBoot-20457.1.29", "26.7.1")):
            sysinfo, device = mac("j700ap", 0x8140, sys_firmware=firmware, macos_ver=macos)
            require(sysinfo, device, self.EDGE)

    def test_an_air_offered_only_26_6_2_on_older_firmware_must_update(self):
        sysinfo, device = mac("j613ap", 0x8122, sys_firmware="iBoot-11881.140.96",
                              macos_ver="15.6", sfr_full_ver="24.7.71.0.0,0")
        with self.assertRaises(FirmwareRequirementError) as raised:
            require(sysinfo, device, ["26.6.2"])
        self.assertEqual(str(raised.exception), "system firmware is older than macOS 26.6.2")

    def test_an_expert_only_entry_is_no_reason_to_update(self):
        expert = IPSW("26.6.2", "26.0", "mBoot-18000.161.10", "25.7.83.0.0,0", True,
                      ["j700ap"], "26.6.2")
        sysinfo, device = mac("j700ap", 0x8140, sys_firmware="mBoot-18000.161.9",
                              macos_ver="26.6", sfr_full_ver="25.7.72.0.0,0")
        minver, avail = available_ipsws([expert], CHIP_MIN_VER, sysinfo, device,
                                        None, False, split_ver)
        with self.assertRaises(FirmwareRequirementError) as raised:
            require_available(minver, avail, split_ver)
        self.assertEqual(str(raised.exception), "no installation firmware fits this Mac")

    def test_no_allowed_firmware_for_this_mac_says_so(self):
        sysinfo, device = mac("j700ap", 0x8140)
        with self.assertRaises(FirmwareRequirementError) as raised:
            require(sysinfo, device, ["13.5", "14.8.3"])
        self.assertEqual(str(raised.exception), "no installation firmware fits this Mac")

    def test_an_installable_mac_is_left_alone(self):
        for device_class, chip in (("j313ap", 0x8103), ("j413ap", 0x8112), ("j613ap", 0x8122)):
            sysinfo, device = mac(device_class, chip)
            require(sysinfo, device, self.EDGE)


if __name__ == "__main__":
    unittest.main()
