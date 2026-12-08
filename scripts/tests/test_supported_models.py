#!/usr/bin/env python3
"""The per-board qualification floor: what each channel offers, and what the
manifest refuses to say."""
from __future__ import annotations

import contextlib
import io
import json
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import supported_models  # noqa: E402

MANIFEST = Path(__file__).resolve().parents[1] / "supported-models.json"


def write(macs: dict, schema: int = supported_models.SCHEMA_VERSION) -> Path:
    directory = Path(tempfile.mkdtemp(prefix="omarchy-floor-"))
    path = directory / "supported-models.json"
    path.write_text(json.dumps({"schema_version": schema, "macs": macs}))
    return path


M4_BOARDS = {
    f"apple,{board}"
    for board in ("j604", "j623", "j624", "j713", "j715", "j773g", "j614s", "j616s", "j773s", "j614c", "j616c", "j575c")
}


class TodaysManifestTests(unittest.TestCase):
    def test_edge_offers_every_m4_and_rc_and_stable_do_not(self) -> None:
        sets = {channel: supported_models.boards_for(channel) for channel in ("edge", "rc", "stable")}
        self.assertEqual(len(sets["stable"]), 35)
        self.assertEqual(sets["rc"], sets["stable"])
        self.assertEqual(set(sets["edge"]) - set(sets["stable"]), M4_BOARDS)
        self.assertTrue(set(sets["stable"]) <= set(sets["rc"]) <= set(sets["edge"]))

    def test_every_m4_names_the_app_that_can_enrol_a_macho_stage_1(self) -> None:
        # Older apps have no AuraStage1 in their native Recovery or Mach-O
        # removal recognition, so a catalog that admits one may not offer
        # execute-window boards (M4, the A18 Pro MacBook Neo, and M5 Air).
        # The M5 bring-up boards need the same app for the same reason, and they
        # are developer boards, which no channel offers.
        macho_edge = M4_BOARDS | {"apple,j700"}
        self.assertEqual(
            supported_models.app_minimums(),
            dict.fromkeys(macho_edge | {"apple,j815", "apple,j714s"}, "2.3.17"),
        )
        self.assertEqual(
            supported_models.app_minimum_errors("2.3.16", supported_models.boards_for("edge")),
            [f"{board} needs app 2.3.17 or newer, but the catalog admits 2.3.16" for board in sorted(macho_edge)],
        )
        self.assertEqual(
            supported_models.app_minimum_errors("2.3.17", supported_models.boards_for("edge")), []
        )
        # rc and stable offer the MacBook Neo, so they require 2.3.17 as well.
        self.assertEqual(
            supported_models.app_minimum_errors("2.3.16", supported_models.boards_for("stable")),
            ["apple,j700 needs app 2.3.17 or newer, but the catalog admits 2.3.16"],
        )
        self.assertEqual(
            supported_models.app_minimum_errors("2.3.17", supported_models.boards_for("stable")), []
        )

    def test_the_remaining_bring_up_boards_are_in_no_channel_and_the_refused_stay_out(self) -> None:
        self.assertEqual(set(supported_models.developer_boards()), {"apple,j815", "apple,j714s"})
        for channel in ("edge", "rc", "stable"):
            offered = supported_models.boards_for(channel)
            for identifier in ("apple,j815", "apple,j714s", "apple,j575d"):
                self.assertNotIn(identifier, offered, f"{identifier} in {channel}")
        self.assertEqual(set(supported_models.refused()), {"apple,j575d"})

    def test_only_the_edge_boards_carry_a_note(self) -> None:
        self.assertEqual(set(supported_models.notes()), M4_BOARDS)

    def test_the_manifest_on_disk_loads(self) -> None:
        self.assertEqual(len(supported_models.load(MANIFEST)), 50)


class LadderTests(unittest.TestCase):
    """Edge's set contains rc's, which contains stable's, by construction."""

    MIXED = {
        "apple,j274": {"qualified": "stable"},
        "apple,j700": {"qualified": "rc"},
        "apple,j616s": {"qualified": "edge", "note": "edge only"},
        "apple,j815": {"qualified": "developer", "note": "bring-up"},
        "apple,j575d": {"refused": "no engine entry"},
    }

    def setUp(self) -> None:
        self.path = write(self.MIXED)

    def test_each_channel_offers_every_board_qualified_at_or_above_it(self) -> None:
        self.assertEqual(
            supported_models.boards_for("edge", self.path),
            ["apple,j274", "apple,j616s", "apple,j700"],
        )
        self.assertEqual(
            supported_models.boards_for("rc", self.path), ["apple,j274", "apple,j700"]
        )
        self.assertEqual(supported_models.boards_for("stable", self.path), ["apple,j274"])

    def test_the_sets_nest_so_no_channel_can_offer_what_a_looser_one_does_not(self) -> None:
        edge = set(supported_models.boards_for("edge", self.path))
        rc = set(supported_models.boards_for("rc", self.path))
        stable = set(supported_models.boards_for("stable", self.path))
        self.assertTrue(stable <= rc <= edge)

    def test_a_developer_board_reaches_no_channel(self) -> None:
        for channel in ("edge", "rc", "stable"):
            self.assertNotIn("apple,j815", supported_models.boards_for(channel, self.path))
        self.assertEqual(
            supported_models.developer_boards(self.path), {"apple,j815": "bring-up"}
        )

    def test_a_note_travels_for_a_board_qualified_for_edge_alone(self) -> None:
        self.assertEqual(supported_models.notes(self.path), {"apple,j616s": "edge only"})


class CoverageTests(unittest.TestCase):
    def setUp(self) -> None:
        self.path = write(LadderTests.MIXED)

    def test_a_catalog_must_enable_every_mac_its_channel_offers(self) -> None:
        errors = supported_models.coverage_errors(["apple,j274"], "edge", self.path)
        self.assertEqual(len(errors), 1)
        self.assertIn("every Mac qualified for edge must be enabled", errors[0])
        self.assertIn("apple,j616s", errors[0])
        self.assertIn("apple,j700", errors[0])

    def test_a_channel_may_not_offer_a_mac_that_has_not_reached_it(self) -> None:
        errors = supported_models.coverage_errors(
            ["apple,j274", "apple,j616s"], "stable", self.path
        )
        self.assertIn("apple,j616s has only qualified for edge, so stable may not offer it", errors)

    def test_refused_and_unknown_macs_are_named_with_a_reason(self) -> None:
        errors = supported_models.coverage_errors(
            ["apple,j274", "apple,j575d", "apple,j999"], "stable", self.path
        )
        self.assertIn("apple,j575d is refused: no engine entry", errors)
        self.assertTrue(any("apple,j999 is not in" in error for error in errors))

    def test_exactly_the_channels_set_passes(self) -> None:
        for channel in ("edge", "rc", "stable"):
            wanted = supported_models.boards_for(channel, self.path)
            self.assertEqual(supported_models.coverage_errors(wanted, channel, self.path), [])

    def test_a_private_catalog_owes_the_fully_qualified_macs_and_may_add_any_other(self) -> None:
        required = supported_models.boards_for("stable", self.path)
        self.assertEqual(supported_models.private_coverage_errors(required, self.path), [])
        # Anything a channel offers may be added; a developer board may not.
        self.assertEqual(
            supported_models.private_coverage_errors(
                required + ["apple,j700", "apple,j616s"], self.path
            ),
            [],
        )
        self.assertEqual(
            supported_models.private_coverage_errors(required + ["apple,j815"], self.path),
            ["apple,j815 is a developer board: only a developer build's sealed catalog offers it"],
        )
        # It is tied to the narrowest channel on purpose: a board reaching edge
        # must not break every private catalog.
        self.assertEqual(
            supported_models.private_coverage_errors([], self.path),
            ["every Mac qualified for stable must be enabled; missing apple,j274"],
        )
        self.assertIn(
            "apple,j575d is refused: no engine entry",
            supported_models.private_coverage_errors(required + ["apple,j575d"], self.path),
        )

    def test_an_unknown_channel_is_refused_rather_than_guessed(self) -> None:
        with self.assertRaises(SystemExit):
            supported_models.boards_for("beta", self.path)
        with self.assertRaises(SystemExit):
            supported_models.coverage_errors([], "developer", self.path)


class AppMinimumTests(unittest.TestCase):
    MACS = {
        "apple,j274": {"qualified": "stable"},
        "apple,j616s": {"qualified": "edge", "note": "edge only", "app_minimum": "2.4.0"},
    }

    def setUp(self) -> None:
        self.path = write(self.MACS)

    def test_a_catalog_may_not_offer_a_mac_its_oldest_app_would_refuse(self) -> None:
        offered = supported_models.boards_for("edge", self.path)
        errors = supported_models.app_minimum_errors("2.3.14", offered, self.path)
        self.assertEqual(
            errors, ["apple,j616s needs app 2.4.0 or newer, but the catalog admits 2.3.14"]
        )

    def test_the_exact_minimum_and_anything_newer_pass(self) -> None:
        offered = supported_models.boards_for("edge", self.path)
        for version in ("2.4.0", "2.4.1", "3.0.0", "2.10.0"):
            self.assertEqual(supported_models.app_minimum_errors(version, offered, self.path), [])

    def test_a_mac_with_no_minimum_constrains_nothing(self) -> None:
        self.assertEqual(
            supported_models.app_minimum_errors("1.0.0", ["apple,j274"], self.path), []
        )

    def test_a_catalog_naming_no_minimum_cannot_carry_a_mac_that_needs_one(self) -> None:
        offered = supported_models.boards_for("edge", self.path)
        errors = supported_models.app_minimum_errors(None, offered, self.path)
        self.assertEqual(
            errors, ["apple,j616s needs app 2.4.0 or newer, but the catalog names no minimum version"]
        )

    def test_the_check_runs_through_catalog_errors(self) -> None:
        catalog = {
            "channel": "edge",
            "installer": {"minimumVersion": "2.3.14"},
            "models": [
                {"deviceIdentifier": identifier, "status": "enabled"}
                for identifier in supported_models.boards_for("edge", self.path)
            ],
        }
        self.assertTrue(
            any("needs app 2.4.0" in error for error in supported_models.catalog_errors(catalog, path=self.path))
        )


class CatalogErrorsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.path = write(LadderTests.MIXED)

    def models(self, channel: str) -> list[dict]:
        noted = supported_models.notes(self.path) if channel == "edge" else {}
        return [
            {"deviceIdentifier": identifier, "status": "enabled"}
            | ({"previewNote": noted[identifier]} if identifier in noted else {})
            for identifier in supported_models.boards_for(channel, self.path)
        ]

    def test_a_catalog_is_judged_by_the_channel_it_names(self) -> None:
        for channel in ("edge", "rc", "stable"):
            catalog = {"channel": channel, "models": self.models(channel)}
            self.assertEqual(supported_models.catalog_errors(catalog, path=self.path), [], channel)

    def test_an_explicit_channel_outranks_the_one_the_catalog_names(self) -> None:
        catalog = {"channel": "edge", "models": self.models("edge")}
        errors = supported_models.catalog_errors(catalog, channel="stable", path=self.path)
        self.assertTrue(any("stable may not offer it" in error for error in errors))

    def test_a_catalog_naming_no_channel_is_judged_as_a_private_one(self) -> None:
        for channel in ("edge", "rc", "stable"):
            catalog = {"models": self.models(channel)}
            self.assertEqual(
                supported_models.catalog_errors(catalog, path=self.path), [], channel
            )
        # Still closed to a Mac the manifest refuses or does not name.
        stray = {"models": self.models("edge") + [
            {"deviceIdentifier": "apple,j575d", "status": "enabled"}
        ]}
        self.assertTrue(supported_models.catalog_errors(stray, path=self.path))

    def test_a_disabled_model_is_named(self) -> None:
        catalog = {"channel": "edge", "models": self.models("edge")}
        catalog["models"][0]["status"] = "disabled"
        self.assertIn(
            "apple,j274 is listed but disabled",
            supported_models.catalog_errors(catalog, path=self.path),
        )


class NoteTests(unittest.TestCase):
    """Edge warns on every board it alone offers; no other channel carries a note."""

    def setUp(self) -> None:
        self.path = write(LadderTests.MIXED)

    def models(self, channel: str, notes: dict[str, str]) -> list[dict]:
        return [
            {"deviceIdentifier": identifier, "status": "enabled"}
            | ({"previewNote": notes[identifier]} if identifier in notes else {})
            for identifier in supported_models.boards_for(channel, self.path)
        ]

    def errors(self, channel: str, notes: dict) -> list[str]:
        catalog = {"channel": channel, "models": self.models(channel, notes)}
        return supported_models.catalog_errors(catalog, path=self.path)

    def test_edge_needs_the_warning_whatever_its_wording(self) -> None:
        self.assertEqual(self.errors("edge", {}),
                         ["apple,j616s has only qualified for edge but carries no preview note"])
        for identifier in ("apple,j616s", "apple,j274"):
            for text in ("", 1):
                self.assertIn(f"{identifier} carries a preview note without text",
                              self.errors("edge", {"apple,j616s": "edge only", identifier: text}))
        self.assertEqual(self.errors("edge", {"apple,j616s": "an older wording"}), [])

    def test_edge_may_still_warn_about_a_board_that_has_moved_on(self) -> None:
        notes = {"apple,j616s": "edge only", "apple,j700": "signed before it reached rc"}
        self.assertEqual(self.errors("edge", notes), [])

    def test_rc_and_stable_refuse_any_note(self) -> None:
        for channel in ("rc", "stable"):
            self.assertEqual(self.errors(channel, {"apple,j274": "careful"}),
                             [f"apple,j274 carries a preview note, which {channel} never shows"])


class MalformedCatalogTests(unittest.TestCase):
    """A malformed catalog is refused, never a crash, by both checks."""

    def setUp(self) -> None:
        self.path = write(LadderTests.MIXED)

    def test_malformed_rows_and_documents_are_refused(self) -> None:
        good = {"deviceIdentifier": "apple,j274", "status": "enabled"}
        for models, expected in (
            (None, "no models list"),
            ({"apple,j274": good}, "no models list"),
            (["apple,j274"], "without an apple,<board> identifier"),
            ([dict(good, deviceIdentifier=["apple,j274"])], "without an apple,<board> identifier"),
            ([good, good], "apple,j274 is listed twice"),
            ([dict(good, status="paused")], "apple,j274 is listed but paused"),
        ):
            for errors in (
                supported_models.catalog_errors({"channel": "stable", "models": models}, path=self.path),
                supported_models.destination_errors({"models": models}, "stable", self.path),
            ):
                self.assertTrue(any(expected in error for error in errors), (models, errors))
        for document in ([], "catalog", None):
            self.assertTrue(supported_models.catalog_errors(document, "stable", self.path))
            self.assertTrue(supported_models.destination_errors(document, "stable", self.path))

    def test_an_app_minimum_that_is_not_text_is_refused(self) -> None:
        path = write({"apple,j274": {"qualified": "stable", "app_minimum": "2.4.0"}})
        self.assertTrue(supported_models.app_minimum_errors(2317, ["apple,j274"], path))

    def test_a_repeated_key_is_refused(self) -> None:
        path = Path(tempfile.mkdtemp()) / "repeated.json"
        self.addCleanup(shutil.rmtree, path.parent)
        path.write_text('{"models": [], "models": []}')
        for arguments in (["check-catalog", str(path)], ["check-destination", str(path), "stable"]):
            with contextlib.redirect_stderr(io.StringIO()) as stderr:
                self.assertEqual(supported_models.main(arguments), 1)
            self.assertIn("repeats a key", stderr.getvalue())
        path.write_text('{"schema_version": 2, "macs": {"apple,j274": {"qualified": "edge", "note": "x"}, '
                        '"apple,j274": {"qualified": "stable"}}}')
        with self.assertRaisesRegex(SystemExit, "repeats a key"):
            supported_models.load(path)


class DestinationTests(unittest.TestCase):
    """What a channel may serve, whatever the catalog was staged for."""

    def setUp(self) -> None:
        self.path = write(LadderTests.MIXED | {
            "apple,j773g": {"qualified": "rc", "app_minimum": "2.4.0"},
        })

    def errors(self, destination: str, *identifiers: str, **fields) -> list[str]:
        models = [{"deviceIdentifier": identifier, "status": "enabled"} for identifier in identifiers]
        return supported_models.destination_errors({"models": models} | fields, destination, self.path)

    def test_a_catalog_signed_for_another_channel_is_refused(self) -> None:
        self.assertEqual(self.errors("stable", "apple,j274", channel="edge"),
                         ["the catalog is signed for edge, not stable"])
        self.assertEqual(self.errors("stable", "apple,j274", channel="stable"), [])

    def test_a_mac_the_channel_does_not_offer_is_refused_in_an_unnamed_catalog_too(self) -> None:
        for identifier in ("apple,j700", "apple,j616s", "apple,j815", "apple,j575d", "apple,j999"):
            self.assertIn(f"stable does not offer {identifier}", self.errors("stable", "apple,j274", identifier))

    def test_an_older_catalog_offering_fewer_macs_may_still_be_served(self) -> None:
        self.assertEqual(self.errors("edge", "apple,j274"), [])
        self.assertEqual(self.errors("stable"), [])

    def test_the_app_floor_follows_the_mac_on_every_channel(self) -> None:
        self.assertTrue(self.errors("rc", "apple,j773g", installer={"minimumVersion": "2.3.9"}))
        self.assertEqual(self.errors("rc", "apple,j773g", installer={"minimumVersion": "2.4.0"}), [])

    def test_a_note_is_refused_off_edge(self) -> None:
        models = [{"deviceIdentifier": "apple,j274", "status": "enabled", "previewNote": "careful"}]
        self.assertTrue(supported_models.destination_errors({"models": models}, "rc", self.path))

    def test_an_unknown_destination_is_not_treated_as_edge(self) -> None:
        with self.assertRaises(SystemExit):
            self.errors("beta", "apple,j274")
        self.assertEqual(supported_models.main(["check-destination", "unread.json", "beta"]), 64)


class ManifestValidationTests(unittest.TestCase):
    def assertRefused(self, macs: dict, fragment: str, schema: int | None = None) -> None:
        path = write(macs, supported_models.SCHEMA_VERSION if schema is None else schema)
        with self.assertRaises(SystemExit) as caught:
            supported_models.load(path)
        self.assertIn(fragment, str(caught.exception))

    def test_an_old_or_future_schema_is_refused(self) -> None:
        self.assertRefused({"apple,j274": {"qualified": "stable"}}, "unsupported schema", schema=1)
        self.assertRefused({"apple,j274": {"qualified": "stable"}}, "unsupported schema", schema=3)

    def test_a_board_needs_exactly_one_of_qualified_and_refused(self) -> None:
        self.assertRefused({"apple,j274": {}}, "must name either")
        self.assertRefused(
            {"apple,j274": {"qualified": "stable", "refused": "no"}}, "must name either"
        )

    def test_an_unknown_qualification_is_refused(self) -> None:
        self.assertRefused({"apple,j274": {"qualified": "beta"}}, "must be qualified for one of")

    def test_a_board_past_edge_may_not_carry_a_note(self) -> None:
        for channel in ("rc", "stable"):
            self.assertRefused(
                {"apple,j274": {"qualified": channel, "note": "careful"}},
                f"has reached {channel}, so its note has nothing to warn about",
            )

    def test_a_board_short_of_rc_needs_a_note(self) -> None:
        for channel in ("developer", "edge"):
            for record in ({}, {"note": ""}, {"note": 1}):
                self.assertRefused({"apple,j274": {"qualified": channel} | record}, "so it needs a note")

    def test_a_refused_board_carries_a_reason_and_nothing_else(self) -> None:
        self.assertRefused({"apple,j274": {"refused": ""}}, "needs a reason")
        self.assertRefused(
            {"apple,j274": {"refused": "no", "note": "hm"}}, "cannot carry note"
        )
        self.assertRefused(
            {"apple,j274": {"refused": "no", "app_minimum": "2.0.0"}}, "cannot carry app_minimum"
        )

    def test_an_app_minimum_is_an_x_y_z_version(self) -> None:
        for value in ("2.4", "v2.4.0", "2.4.0-rc1", "", "latest"):
            self.assertRefused(
                {"apple,j274": {"qualified": "stable", "app_minimum": value}},
                "needs an X.Y.Z app_minimum",
            )

    def test_an_unknown_key_is_refused_rather_than_ignored(self) -> None:
        self.assertRefused(
            {"apple,j274": {"qualified": "stable", "chanel": "edge"}}, "unknown keys: chanel"
        )

    def test_a_board_identifier_must_look_like_one(self) -> None:
        for identifier in ("j274", "apple,", "Apple,J274", "apple,j274!", "apple,j 274"):
            self.assertRefused({identifier: {"qualified": "stable"}}, "is not an apple,<board>")

    def test_a_k_series_board_identifier_is_accepted(self) -> None:
        # Some M5 Pro and Max boards are k-prefixed; nothing may assume apple,j.
        path = write({"apple,k116c": {"qualified": "developer", "note": "M5 Max 16-inch"}})
        self.assertEqual(list(supported_models.load(path)), ["apple,k116c"])

    def test_an_empty_manifest_is_refused(self) -> None:
        self.assertRefused({}, "macs maps each Mac to a record")


if __name__ == "__main__":
    unittest.main()
