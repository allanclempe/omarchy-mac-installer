#!/usr/bin/env python3
"""The release pipeline's workflows: what can trigger them, what each job
waits for, where secrets go, and that VM acceptance runs only for main, on
the guard's say-so, and fails closed.

The workflows are read as text (no YAML library on the runners' Pythons), by
indentation, as GitHub's own layout of these files has it. Step scripts that
decide something (plan's refusal, acceptance's guard and gate) are extracted
and run, and so is the evidence record writer.
"""
from __future__ import annotations

import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WORKFLOWS = ROOT / ".github" / "workflows"
SCRIPTS = ROOT / "scripts"
PIPELINE = WORKFLOWS / "mac-release-pipeline.yml"
ACCEPTANCE = WORKFLOWS / "mac-acceptance.yml"
IMAGE = WORKFLOWS / "mac-image.yml"
RECOVERY_APP = WORKFLOWS / "recovery-app.yml"
CONFIG = ROOT / ".github" / "mac-release-pipeline.json"
SHA = "a" * 64
# The image name for SHA: lane, date, package set id and image id.
IMAGE_NAME = f"omarchy-mac-edge-2026.10.14-0123456789ab-{SHA[:12]}"
RUN_URL = "https://github.com/omacom/omarchy-mac-installer/actions/runs/1"


def load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


upload = load("mac_upload", SCRIPTS / "mac-upload.py")
catalog = load("catalog_release", SCRIPTS / "catalog_release.py")
fixture = load("mac_upload_fixture", SCRIPTS / "tests" / "make-mac-upload-fixture.py")
image_fixtures = load("image_builder_fixtures", ROOT / "image-builder" / "test" / "fixtures.py")


def text(path: Path) -> str:
    return path.read_text()


def lines(path: Path) -> list[str]:
    return [line for line in text(path).splitlines() if not line.lstrip().startswith("#")]


def triggers(path: Path) -> set[str]:
    found, inside = set(), False
    for line in lines(path):
        if line == "on:":
            inside = True
        elif inside and line and not line.startswith(" "):
            break
        elif inside and re.match(r"^  [a-z_]+:", line):
            found.add(line.strip().split(":")[0])
    return found


def jobs(path: Path) -> dict[str, str]:
    """Each job's lines, keyed by job id."""
    found: dict[str, list[str]] = {}
    current, inside = None, False
    for line in lines(path):
        if line == "jobs:":
            inside = True
        elif inside and line and not line.startswith(" "):
            break
        elif inside and (match := re.match(r"^  ([a-z][a-z0-9-]*):$", line)):
            current = match.group(1)
            found[current] = []
        elif inside and current:
            found[current].append(line)
    return {job: "\n".join(body) for job, body in found.items()}


def field(job: str, name: str) -> str:
    match = re.search(rf"^    {re.escape(name)}: (.*)$", job, re.M)
    return match.group(1) if match else ""


def step_script(path: Path, step: str) -> str:
    """The run block of the step named STEP, dedented."""
    body = text(path).splitlines()
    start = body.index(f"      - name: {step}")
    run = next(index for index in range(start + 1, len(body)) if body[index].strip() == "run: |")
    script = []
    for line in body[run + 1:]:
        if line.strip() and not line.startswith(" " * 10):
            break
        script.append(line)
    return textwrap.dedent("\n".join(script))


class Triggers(unittest.TestCase):
    EXPECTED = {
        "mac-release-pipeline.yml": {"workflow_dispatch"},
        "mac-acceptance.yml": {"workflow_call", "workflow_dispatch"},
        "mac-image.yml": {"workflow_call", "workflow_dispatch"},
        "recovery-image.yml": {"workflow_dispatch"},
        "recovery-app.yml": {"workflow_call"},
        "mac-upload.yml": {"workflow_call", "workflow_dispatch"},
        "mac-catalog.yml": {"workflow_call", "workflow_dispatch"},
        "edge-dispatch.yml": {"repository_dispatch"},
        "release-dispatch.yml": {"repository_dispatch"},
        "mac-mirror.yml": {"workflow_dispatch"},
        "mac-pipeline-pins.yml": {"release", "workflow_dispatch"},
    }

    def test_no_pipeline_workflow_runs_for_pull_requests_pushes_or_other_runs(self):
        for name, expected in self.EXPECTED.items():
            with self.subTest(name):
                self.assertEqual(triggers(WORKFLOWS / name), expected)

    def test_edge_publishes_start_the_pipeline_not_the_bare_build(self):
        dispatch = text(WORKFLOWS / "edge-dispatch.yml")
        self.assertIn('gh workflow run mac-release-pipeline.yml --repo "$REPOSITORY" --ref "$DEFAULT_BRANCH" -f dry-run=false',
                      dispatch)
        self.assertNotRegex(dispatch, r"gh workflow run mac-image\.yml")

    def test_a_manual_run_is_a_dry_run_unless_asked(self):
        self.assertRegex(text(PIPELINE), r"dry-run:\n        description: [^\n]*\n        type: boolean\n        default: true")

    def test_edge_publishes_land_on_r2(self):
        self.assertRegex(text(PIPELINE), r"host:\n        description: [^\n]*\n        type: choice\n"
                                         r"        options: \[r2, github-release\]\n        default: r2")
        self.assertNotIn("-f host=", text(WORKFLOWS / "edge-dispatch.yml"))


class Ordering(unittest.TestCase):
    def setUp(self) -> None:
        self.jobs = jobs(PIPELINE)

    def test_the_chain_is_build_acceptance_inputs_upload_catalog(self):
        self.assertEqual(list(self.jobs), ["plan", "build", "acceptance", "catalog-inputs", "upload", "catalog"])
        self.assertEqual(field(self.jobs["build"], "needs"), "plan")
        self.assertEqual(field(self.jobs["acceptance"], "needs"), "build")
        self.assertEqual(field(self.jobs["upload"], "needs"), "[plan, build, acceptance, catalog-inputs]")
        self.assertEqual(field(self.jobs["catalog-inputs"], "needs"), "[plan, acceptance]")
        self.assertEqual(field(self.jobs["catalog"], "needs"), "[plan, build, acceptance, upload, catalog-inputs]")
        for job, workflow in (("build", "mac-image"), ("acceptance", "mac-acceptance"), ("upload", "mac-upload"),
                              ("catalog", "mac-catalog")):
            self.assertEqual(field(self.jobs[job], "uses"), f"./.github/workflows/{workflow}.yml")

    def test_upload_and_catalog_never_run_without_passing_evidence(self):
        passed = "needs.acceptance.outputs.result == 'pass'"
        for job in ("upload", "catalog-inputs"):
            self.assertEqual(field(self.jobs[job], "if"), passed)
        self.assertEqual(field(self.jobs["catalog"], "if"), f"{passed} && !inputs.dry-run")
        for job in ("upload", "catalog-inputs", "catalog"):
            condition = field(self.jobs[job], "if")
            # A status function would let a job run after a failed need.
            self.assertNotRegex(condition, r"always\(\)|failure\(\)|cancelled\(\)|success\(\)")
        # Nothing becomes public before the catalog's inputs are known good.
        self.assertIn("catalog-inputs", field(self.jobs["upload"], "needs"))

    def test_the_acceptance_result_is_its_gate_not_a_default(self):
        acceptance = jobs(ACCEPTANCE)["acceptance"]
        self.assertIn("result: ${{ steps.gate.outputs.result }}", acceptance)
        self.assertIn("value: ${{ jobs.acceptance.outputs.result }}", text(ACCEPTANCE))

    def test_the_catalog_takes_what_the_upload_verified(self):
        upload_job, catalog_job = self.jobs["upload"], self.jobs["catalog"]
        for line in ("image-sha256: ${{ needs.build.outputs.sha256 }}", "dry-run: ${{ inputs.dry-run }}",
                     "evidence-artifact: ${{ needs.acceptance.outputs.evidence-artifact }}",
                     "evidence-run-id: ${{ needs.acceptance.outputs.evidence-run-id }}",
                     "make-public: ${{ !inputs.dry-run }}"):
            self.assertIn(line, upload_job)
        for line in ("image: ${{ needs.build.outputs.name }}", "payload: ${{ needs.upload.outputs.payload }}",
                     "installer-data: ${{ needs.upload.outputs.installer-data }}",
                     "evidence: ${{ needs.upload.outputs.evidence }}", "channel: ${{ needs.plan.outputs.lane }}",
                     "sequence: ${{ needs.build.outputs.built-at }}", "dry-run: false"):
            self.assertIn(line, catalog_job)

    def test_called_workflows_declare_what_the_pipeline_reads(self):
        for workflow, outputs in (("mac-image.yml", ("name", "payload", "sha256", "built-at")),
                                  ("mac-acceptance.yml", ("result", "evidence-artifact", "evidence-run-id")),
                                  ("mac-upload.yml", ("payload", "installer-data", "evidence"))):
            for output in outputs:
                with self.subTest(f"{workflow} {output}"):
                    self.assertRegex(text(WORKFLOWS / workflow),
                                     rf"\n      {re.escape(output)}:\n        description: [^\n]*\n        value: \$\{{\{{ jobs\.")

    def test_pipeline_concurrency_is_job_scoped_so_catalog_approval_never_blocks_builds(self):
        # Workflow-level concurrency holds the lane while a run sits waiting on
        # catalog-release approval, starving newer runs on that lane.
        self.assertNotRegex("\n".join(lines(PIPELINE)), r"""(?m)^["']?concurrency["']?\s*:""")
        build_job = self.jobs["build"]
        self.assertIn(
            "group: mac-release-pipeline-build-${{ needs.plan.outputs.lane }}${{ inputs.dry-run && format('-dryrun-{0}', github.run_id) || '' }}",
            build_job,
        )
        self.assertIn("dry-run: ${{ inputs.dry-run }}", build_job)
        self.assertIn("cancel-in-progress: false", build_job)
        self.assertIn(
            "group: mac-image-${{ inputs.lane || 'edge' }}${{ inputs.dry-run && format('-dryrun-{0}', github.run_id) || '' }}",
            text(IMAGE),
        )
        upload_job = self.jobs["upload"]
        self.assertIn(
            "group: mac-release-pipeline-upload-${{ needs.plan.outputs.lane }}${{ inputs.dry-run && format('-dryrun-{0}', github.run_id) || '' }}",
            upload_job,
        )
        self.assertIn("cancel-in-progress: false", upload_job)
        acceptance_job = jobs(ACCEPTANCE)["acceptance"]
        group_match = re.search(r"^\s*group:\s*(.+)$", acceptance_job, re.M)
        self.assertIsNotNone(group_match)
        group_template = group_match.group(1).strip()
        self.assertTrue(group_template.startswith("mac-acceptance-vm${{"))
        expr_match = re.fullmatch(r"mac-acceptance-vm\$\{\{\s*(.+?)\s*\}\}", group_template)
        self.assertIsNotNone(expr_match)

        def eval_gha_expr(expr: str, runner: str, dry_run: bool, artifact: str, run_id: str) -> str:
            # Evaluate the workflow's actual GitHub Actions expression using GHA
            # truthiness (empty string is falsy) so faulty `cond && '' || x` fails.
            py_expr = expr
            py_expr = py_expr.replace("needs.guard.outputs.runner", "runner")
            py_expr = py_expr.replace("inputs.dry-run", "dry_run")
            py_expr = py_expr.replace("inputs.image-artifact", "artifact")
            py_expr = py_expr.replace("github.run_id", "run_id")
            py_expr = py_expr.replace("&&", " and ").replace("||", " or ")
            return "mac-acceptance-vm" + str(
                eval(
                    py_expr,
                    {"__builtins__": {}},
                    {
                        "runner": runner,
                        "dry_run": dry_run,
                        "artifact": artifact,
                        "run_id": run_id,
                        "format": lambda fmt, *args: fmt.format(*args),
                        "startsWith": lambda s, prefix: s.lower().startswith(prefix.lower()),
                        "contains": lambda s, needle: needle.lower() in s.lower(),
                    },
                )
            )

        ns = '["namespace-profile-arm64-linux-apple-12x32"]'
        custom = '["self-hosted","linux","arm64","mac-acceptance"]'
        self.assertEqual(
            eval_gha_expr(expr_match.group(1), ns, False, "omarchy-mac-edge-2026.12.14", "99"),
            "mac-acceptance-vm-edge",
        )
        self.assertEqual(
            eval_gha_expr(expr_match.group(1), ns, False, "omarchy-mac-4.6.1-rc1-2026.12.14", "99"),
            "mac-acceptance-vm-rc",
        )
        self.assertEqual(
            eval_gha_expr(expr_match.group(1), ns, False, "omarchy-mac-4.6.1-r1-2026.12.14", "99"),
            "mac-acceptance-vm-stable",
        )
        self.assertEqual(
            eval_gha_expr(expr_match.group(1), ns, True, "omarchy-mac-edge-2026.12.14", "99"),
            "mac-acceptance-vm-dryrun-99",
        )
        self.assertEqual(
            eval_gha_expr(expr_match.group(1), ns, True, "omarchy-mac-edge-2026.12.14", "100"),
            "mac-acceptance-vm-dryrun-100",
        )
        for dry_run in (False, True):
            for artifact in (
                "omarchy-mac-edge-2026.12.14",
                "omarchy-mac-4.6.1-rc1-2026.12.14",
                "omarchy-mac-4.6.1-r1-2026.12.14",
            ):
                self.assertEqual(
                    eval_gha_expr(expr_match.group(1), custom, dry_run, artifact, "99"),
                    "mac-acceptance-vm",
                )
        prepare_job = jobs(WORKFLOWS / "mac-catalog.yml")["prepare"]
        self.assertIn(
            "group: mac-catalog-prepare-${{ inputs.channel }}${{ inputs.dry-run && format('-dryrun-{0}', github.run_id) || '' }}",
            prepare_job,
        )
        self.assertIn("cancel-in-progress: false", prepare_job)
        sign_jobs = jobs(WORKFLOWS / "mac-catalog-sign.yml")
        self.assertIn("group: mac-catalog-sign-${{ inputs.channel }}", sign_jobs["sign"])
        self.assertIn("group: mac-catalog-publish-${{ inputs.channel }}", sign_jobs["publish"])


class Lanes(unittest.TestCase):
    """A run without a release tag is an edge run, as the edge trigger starts it; a release tag makes
    an rc run, which builds the rc image for that tag and publishes to catalog-rc after acceptance."""

    def plan(self, tag: str = "", revision: str = "", ref: str = "refs/heads/main", final_on_rc: str = "false",
             builder_ref: str = "") -> tuple[int, str]:
        directory = Path(tempfile.mkdtemp(prefix="omarchy-pipeline-plan-"))
        self.addCleanup(shutil.rmtree, directory)
        output = directory / "output"
        output.write_text("")
        env = {"PATH": os.environ["PATH"], "EVENT": "workflow_dispatch", "GITHUB_REF": ref, "DRY_RUN": "true",
               "RELEASE_TAG": tag, "MAC_REVISION": revision, "FINAL_TAG_ON_RC": final_on_rc,
               "BUILDER_REF": builder_ref, "GITHUB_OUTPUT": str(output)}
        result = subprocess.run(["bash", "--noprofile", "--norc", "-c", step_script(PIPELINE, "Refuse a run off main")],
                                cwd=ROOT, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True)
        self.output = result.stdout + result.stderr
        return result.returncode, output.read_text()

    def test_a_run_without_a_tag_is_edge(self):
        self.assertEqual(self.plan(), (0, "lane=edge\nrelease-tag=\nmac-revision=\n"), self.output)

    def test_a_release_tag_makes_an_rc_run_at_revision_one_by_default(self):
        self.assertEqual(self.plan("v4.5.0-rc2"), (0, "lane=rc\nrelease-tag=v4.5.0-rc2\nmac-revision=1\n"), self.output)
        self.assertEqual(self.plan("v4.5.0-rc2", "3")[1], "lane=rc\nrelease-tag=v4.5.0-rc2\nmac-revision=3\n")

    def test_a_final_tag_makes_a_stable_run_at_revision_one_by_default(self):
        self.assertEqual(self.plan("v4.5.0"), (0, "lane=stable\nrelease-tag=v4.5.0\nmac-revision=1\n"), self.output)
        self.assertEqual(self.plan("v4.5.0", "2")[1], "lane=stable\nrelease-tag=v4.5.0\nmac-revision=2\n")

    def test_a_final_tag_goes_to_rc_only_when_the_run_asks(self):
        self.assertEqual(self.plan("v4.5.0", final_on_rc="true"), (0, "lane=rc\nrelease-tag=v4.5.0\nmac-revision=1\n"), self.output)
        self.assertEqual(self.plan("v4.5.0", final_on_rc="false")[1], "lane=stable\nrelease-tag=v4.5.0\nmac-revision=1\n")
        for tag in ("", "v4.5.0-rc3", "v4.5"):
            with self.subTest(tag=tag):
                self.assertEqual(self.plan(tag, final_on_rc="true"), (1, ""))

    def test_a_malformed_tag_or_revision_never_reaches_the_build(self):
        for tag, revision in (("v4.5", ""), ("4.5.0", ""), ("v04.5.0", ""), ("v4.5.0;id", ""), ("v4.5.0", "0"), ("4.5.0-rc2", ""), ("v4.5.0-rc2;id", ""), ("v4.5.0-rc0", ""),
                              ("v4.5.0-rc2", "0"), ("v4.5.0-rc2", "1a"), ("", "2")):
            with self.subTest(tag=tag, revision=revision):
                self.assertEqual(self.plan(tag, revision), (1, ""))

    def test_a_builder_ref_is_a_full_sha_for_an_rc_or_stable_run_only(self):
        sha = "0123456789abcdef0123456789abcdef01234567"
        self.assertEqual(self.plan("v4.5.0-rc2", builder_ref=sha), (0, "lane=rc\nrelease-tag=v4.5.0-rc2\nmac-revision=1\n"),
                         self.output)
        self.assertEqual(self.plan("v4.5.0", builder_ref=sha), (0, "lane=stable\nrelease-tag=v4.5.0\nmac-revision=1\n"),
                         self.output)
        self.assertEqual(self.plan(builder_ref=sha), (1, ""))
        self.assertIn("rc or stable respin only", self.output)
        for ref in (sha[:12], "main", sha.upper(), sha + "0"):
            with self.subTest(ref=ref):
                self.assertEqual(self.plan("v4.5.0-rc2", builder_ref=ref), (1, ""))
                self.assertIn("builder-ref must be a full commit sha", self.output)
        self.assertEqual(self.plan("v4.5.0-rc2", ref="refs/heads/feature"), (1, ""))

    def test_the_build_takes_the_lane_and_the_catalog_its_channel(self):
        pipeline = jobs(PIPELINE)
        for line in ("lane: ${{ needs.plan.outputs.lane }}", "release-tag: ${{ needs.plan.outputs.release-tag }}",
                     "mac-revision: ${{ needs.plan.outputs.mac-revision }}"):
            self.assertIn(line, pipeline["build"])
        self.assertIn("channel: ${{ needs.plan.outputs.lane }}", pipeline["catalog"])
        # catalog-rc, like catalog-edge, waits for passing VM acceptance and a real run.
        self.assertEqual(field(pipeline["catalog"], "if"), "needs.acceptance.outputs.result == 'pass' && !inputs.dry-run")

    def test_the_image_build_defaults_to_edge_and_reads_its_inputs_from_the_environment(self):
        image = text(IMAGE)
        self.assertEqual(image.count("        default: edge\n"), 2, "both triggers default to the edge lane")
        self.assertIn("group: mac-image-${{ inputs.lane || 'edge' }}", image)
        self.assertIn("name: Build the ${{ inputs.lane || 'edge' }} image", image)
        for name, value in (("LANE", "${{ inputs.lane || 'edge' }}"), ("RELEASE_TAG", "${{ inputs.release-tag }}"),
                            ("MAC_REVISION", "${{ inputs.mac-revision }}")):
            self.assertIn(f"      {name}: {value}\n", image)
        build = jobs(IMAGE)["build"]
        run_blocks = re.findall(r"run: \|\n((?:          .*\n|\n)+)", text(IMAGE))
        self.assertTrue(run_blocks)
        for block in run_blocks:
            self.assertNotIn("${{ inputs.", block, "inputs reach scripts only through the environment")
        self.assertIn('--channel "$LANE"', build)
        self.assertIn('${RELEASE_TAG:+--release-tag "$RELEASE_TAG"}', build)

    def test_the_signer_takes_evidence_for_every_lane(self):
        sign = text(WORKFLOWS / "mac-catalog-sign.yml")
        self.assertIn("evidence:edge | evidence:rc | evidence:stable)", sign)
        self.assertIn("options: [edge, rc, stable]", text(WORKFLOWS / "mac-catalog.yml"))


class Secrets(unittest.TestCase):
    def test_secrets_are_inherited_only_into_the_catalog_signer(self):
        # The pipeline passes the key by name. A workflow may forward what it
        # was given with inherit only into the signing workflow (mac-catalog.yml
        # into mac-catalog-sign.yml, once that split lands).
        for workflow in sorted(WORKFLOWS.glob("*.yml")):
            for job, body in jobs(workflow).items():
                if re.search(r"(?m)^    secrets:\s*inherit", body):
                    with self.subTest(f"{workflow.name} {job}"):
                        self.assertEqual(field(body, "uses"), "./.github/workflows/mac-catalog-sign.yml")

    R2_SECRETS = ("R2_ENDPOINT", "R2_ACCESS_KEY_ID", "R2_SECRET_ACCESS_KEY")

    def test_the_pipeline_passes_the_catalog_key_to_the_catalog_and_r2_to_upload_and_catalog(self):
        pipeline_jobs = jobs(PIPELINE)
        r2 = [f"{name}: ${{{{ secrets.{name} }}}}" for name in self.R2_SECRETS]
        for job, body in pipeline_jobs.items():
            with self.subTest(job):
                expected = {
                    "catalog": ["CATALOG_SIGNING_KEY: ${{ secrets.CATALOG_SIGNING_KEY }}", *r2],
                    "upload": r2,
                }.get(job, [])
                self.assertEqual([line.strip() for line in body.splitlines() if "secrets." in line], expected)
                self.assertNotIn("environment:", body)

    # Who reads the R2 key: the image upload and the catalog publish, each in
    # publish and only when its host is r2. Every other job only passes it on.
    R2_READERS = {
        "mac-upload.yml upload": "inputs.host == 'r2' && secrets.R2_",
        "mac-catalog-sign.yml publish": "contains(inputs.catalog-hosts, 'r2') && secrets.R2_",
        "mac-mirror.yml mirror": "${{ secrets.R2_",
    }
    R2_PASSERS = ("./.github/workflows/mac-upload.yml", "./.github/workflows/mac-catalog.yml")

    def test_r2_credentials_are_read_only_by_the_upload_and_catalog_publish_in_publish(self):
        readers = []
        for workflow in sorted(WORKFLOWS.glob("*.yml")):
            for job, body in jobs(workflow).items():
                if not any(f"secrets.{name}" in body for name in self.R2_SECRETS):
                    continue
                name = f"{workflow.name} {job}"
                with self.subTest(name):
                    if field(body, "uses").startswith("./.github/workflows/"):
                        self.assertIn(field(body, "uses"), self.R2_PASSERS)
                        for secret in self.R2_SECRETS:
                            self.assertRegex(body, rf"(?m)^      {secret}: \$\{{\{{ secrets\.{secret} \}}\}}$")
                    else:
                        readers.append(name)
                        self.assertIn(field(body, "environment").strip("'"),
                                      ("publish", "${{ (!inputs.dry-run || inputs.host == 'r2') && 'publish' || '' }}",
                                       "${{ contains(inputs.catalog-hosts, 'r2') && 'publish' || '' }}"))
                        for line in body.splitlines():
                            if "secrets.R2_" in line:
                                self.assertIn(self.R2_READERS.get(name, "unexpected reader"), line)
        self.assertEqual(sorted(readers), sorted(self.R2_READERS))

    def test_the_mirror_runs_by_hand_from_main_only(self):
        mirror = text(WORKFLOWS / "mac-mirror.yml")
        self.assertEqual(triggers(WORKFLOWS / "mac-mirror.yml"), {"workflow_dispatch"})
        job = jobs(WORKFLOWS / "mac-mirror.yml")["mirror"]
        self.assertEqual(field(job, "if"), "github.repository == 'omacom/omarchy-mac-installer' && github.ref == 'refs/heads/main'")
        self.assertEqual(field(job, "environment"), "publish")
        self.assertEqual(field(job, "runs-on"), "ubuntu-24.04")
        self.assertIn("\npermissions: {}\n", mirror)
        self.assertRegex(job, r"\n    permissions:\n      contents: read # [^\n]*\n    concurrency:")
        self.assertNotIn("pull_request", mirror)

    def test_catalogs_stay_on_github_until_r2_is_chosen(self):
        for workflow in ("mac-catalog.yml", "mac-catalog-sign.yml"):
            with self.subTest(workflow):
                self.assertRegex(text(WORKFLOWS / workflow),
                                 r"catalog-hosts:\n        description: [^\n]*\n        type: string\n        default: github-release")
        self.assertNotIn("catalog-hosts", text(WORKFLOWS / "mac-promote.yml"))
        self.assertNotIn("catalog-hosts", text(PIPELINE))
        catalog = text(WORKFLOWS / "mac-catalog.yml")
        self.assertRegex(catalog, r"catalog-hosts:\n        description: [^\n]*\n        type: choice\n"
                                  r"        options: \[github-release, 'r2,github-release'\]\n        default: github-release")
        self.assertIn("catalog-hosts: ${{ inputs.catalog-hosts }}", jobs(WORKFLOWS / "mac-catalog.yml")["release"])

    def test_the_key_is_read_only_in_the_catalog_release_environment(self):
        # Wherever the signing job lives, only a job in catalog-release reads
        # the key; other jobs may only pass it on to a called workflow.
        readers = []
        for workflow in sorted(WORKFLOWS.glob("*.yml")):
            for job, body in jobs(workflow).items():
                if "secrets.CATALOG_SIGNING_KEY" not in body:
                    continue
                with self.subTest(f"{workflow.name} {job}"):
                    if field(body, "uses").startswith("./.github/workflows/"):
                        self.assertRegex(body, r"(?m)^      CATALOG_SIGNING_KEY: \$\{\{ secrets\.CATALOG_SIGNING_KEY \}\}$")
                    else:
                        self.assertEqual(field(body, "environment"), "catalog-release")
                        readers.append(f"{workflow.name} {job}")
        self.assertEqual(len(readers), 1, readers)

    def test_build_and_acceptance_hold_no_secrets(self):
        for workflow in ("mac-image.yml", "mac-acceptance.yml"):
            with self.subTest(workflow):
                self.assertNotIn("secrets.", text(WORKFLOWS / workflow))

    def test_a_real_upload_and_an_r2_dry_run_run_in_the_publish_environment(self):
        self.assertEqual(field(jobs(WORKFLOWS / "mac-upload.yml")["upload"], "environment"),
                         "${{ (!inputs.dry-run || inputs.host == 'r2') && 'publish' || '' }}")


class Hardening(unittest.TestCase):
    PIPELINE_FILES = ("mac-release-pipeline.yml", "mac-acceptance.yml", "mac-image.yml", "recovery-app.yml",
                      "mac-upload.yml", "mac-catalog.yml", "edge-dispatch.yml", "release-dispatch.yml", "mac-mirror.yml")

    def test_every_action_is_pinned_to_a_commit(self):
        for workflow in sorted(WORKFLOWS.glob("*.yml")):
            for line in lines(workflow):
                if "uses: " not in line:
                    continue
                with self.subTest(f"{workflow.name}: {line.strip()}"):
                    target = line.split("uses: ", 1)[1]
                    if target.startswith("./"):
                        self.assertRegex(target, r"^\./\.github/workflows/[a-z0-9-]+\.yml$")
                        self.assertTrue((ROOT / target).is_file())
                    else:
                        self.assertRegex(target, r"^[A-Za-z0-9-]+/[A-Za-z0-9._/-]+@[0-9a-f]{40} # v[0-9]")

    def test_permissions_start_from_nothing_and_every_job_names_its_own(self):
        self.assertIn("\npermissions:\n  contents: read\n", text(WORKFLOWS / "mac-image.yml"))
        for name in ("mac-upload.yml", "mac-catalog.yml", "edge-dispatch.yml", "release-dispatch.yml"):
            self.assertIn("\npermissions: {}\n", text(WORKFLOWS / name))
        for name in ("mac-release-pipeline.yml", "mac-acceptance.yml"):
            with self.subTest(name):
                self.assertIn("\npermissions: {}\n", text(WORKFLOWS / name))
                for job, body in jobs(WORKFLOWS / name).items():
                    self.assertRegex(body, r"(?m)^    permissions:", f"{name} job {job} names no permissions")

    def test_no_workflow_checks_out_with_persisted_credentials(self):
        for name in self.PIPELINE_FILES:
            body = text(WORKFLOWS / name)
            with self.subTest(name):
                self.assertEqual(body.count("uses: actions/checkout@"), body.count("persist-credentials: false"))


DEFAULT_RUNNER = '["namespace-profile-arm64-linux-apple-12x32"]'
HARNESS_COMMIT = "c" * 40
PASSING_RUN = """scenarios=first-boot conversion second-boot
ok - set: IMAGE (unsigned), PROVENANCE and a passed INSPECTION agree
harness_commit=cccc
ok - first-boot: every deferred hardware step completed
skip - first-boot: default audio sink (no Apple audio device in a VM)
ok - first-boot: encrypt.state records phase=declined
ok - conversion: root converted to LUKS2 in the initrd
ok - conversion: encrypt.state finished
ok - second-boot: Limine's command line asks for the disk password
"""


def runs_on(job: str) -> str:
    return field(job, "runs-on")


def hosted(job: str) -> bool:
    return re.fullmatch(r"(ubuntu|macos|windows)-[0-9a-z.-]+", runs_on(job)) is not None


class AcceptanceJobs(unittest.TestCase):
    """mac-acceptance.yml: a GitHub-hosted guard in front of the VM runner,
    and a GitHub-hosted attestation after it."""

    def setUp(self) -> None:
        self.jobs = jobs(ACCEPTANCE)

    def test_the_harness_and_cleanup_steps_turn_off_errexit(self):
        # The bash shell runs with -e: a failing harness would skip writing its
        # status, and pkill finding nothing would end the cleanup at once.
        workflow = text(ACCEPTANCE)
        for name in ("Run the harness", "Remove the image and the run's disks"):
            after = workflow[workflow.index(f"- name: {name}"):]
            first = re.search(r"^\s+set .*$", after, re.M).group(0).strip()
            self.assertTrue(first.startswith("set +e"), f"{name} starts with {first!r}")

    def test_the_jobs_are_guard_vm_attest(self):
        self.assertEqual(list(self.jobs), ["guard", "acceptance", "attest"])
        self.assertEqual(field(self.jobs["acceptance"], "needs"), "guard")
        self.assertEqual(field(self.jobs["attest"], "needs"), "acceptance")
        self.assertEqual(field(self.jobs["attest"], "if"), "needs.acceptance.outputs.result == 'pass'")

    def test_only_the_guard_decides_where_the_vm_job_runs(self):
        self.assertTrue(hosted(self.jobs["guard"]))
        self.assertTrue(hosted(self.jobs["attest"]))
        self.assertEqual(runs_on(self.jobs["acceptance"]), "${{ fromJSON(needs.guard.outputs.runner) }}")
        self.assertEqual(field(self.jobs["guard"], "if"), "github.repository == 'omacom/omarchy-mac-installer'")

    def test_every_job_off_github_hosted_runners_refuses_pull_requests(self):
        # Namespace's runners are ours. A job on one either waits for a
        # GitHub-hosted guard (acceptance's, which also checks its inputs and
        # picks the runner) or carries the same refusal in its own condition,
        # which GitHub evaluates before the job reaches a runner.
        refusal = ("github.repository == 'omacom/omarchy-mac-installer'",
                   "github.event_name != 'pull_request'", "github.event_name != 'pull_request_target'")
        for workflow in sorted(WORKFLOWS.glob("*.yml")):
            for job, body in jobs(workflow).items():
                if field(body, "uses") or hosted(body):
                    continue
                with self.subTest(f"{workflow.name} {job}"):
                    if "guard" in field(body, "needs"):
                        guard = jobs(workflow)["guard"]
                        self.assertTrue(hosted(guard))
                        self.assertEqual(field(guard, "if"), refusal[0])
                        self.assertIn("pull_request_target", guard)
                    else:
                        for condition in refusal:
                            self.assertIn(condition, body)

    def test_the_image_is_built_only_from_main(self):
        self.assertIn("github.ref == 'refs/heads/main'", jobs(WORKFLOWS / "mac-image.yml")["build"])

    def test_no_pull_request_workflow_can_reach_the_lab_runner(self):
        for workflow in sorted(WORKFLOWS.glob("*.yml")):
            if not triggers(workflow) & {"pull_request", "pull_request_target"}:
                continue
            with self.subTest(workflow.name):
                for job, body in jobs(workflow).items():
                    self.assertTrue(hosted(body) or field(body, "uses").startswith("./"), f"{job} runs on {runs_on(body)}")
                self.assertNotIn("omarchy-m2-lab", text(workflow))
                self.assertNotIn("self-hosted", text(workflow))
                self.assertNotIn("mac-acceptance.yml", text(workflow))

    def test_the_default_runner_is_the_lab_label_in_every_place(self):
        body = text(ACCEPTANCE)
        self.assertEqual(body.count(f"default: '{DEFAULT_RUNNER}'"), 2)
        self.assertEqual(body.count(f"DEFAULT_RUNNER: '{DEFAULT_RUNNER}'"), 1)
        self.assertIn("Apple-backed Linux ARM64 runner: the ARM runner with KVM", body)

    def test_permissions_are_the_least_each_job_needs(self):
        def permissions(job: str) -> dict[str, str]:
            block = re.search(r"(?m)^    permissions:\n((?:      .*\n?)+)", self.jobs[job] + "\n").group(1)
            return {line.split(":")[0].strip(): line.split(":", 1)[1].split("#")[0].strip() for line in block.splitlines()}
        self.assertEqual(permissions("guard"), {"contents": "read"})
        self.assertEqual(permissions("acceptance"), {"contents": "read", "actions": "read", "attestations": "read"})
        self.assertEqual(permissions("attest"), {"contents": "read", "id-token": "write", "attestations": "write"})

    def test_the_vm_job_runs_in_the_acceptance_environment(self):
        self.assertEqual(field(self.jobs["acceptance"], "environment"), "acceptance")
        self.assertEqual(field(self.jobs["guard"], "environment"), "")

    def test_the_harness_is_pinned_to_a_full_commit(self):
        match = re.search(r"(?m)^  HARNESS_COMMIT: ([0-9a-f]+)$", text(ACCEPTANCE))
        self.assertIsNotNone(match)
        self.assertRegex(match.group(1), r"^[0-9a-f]{40}$")
        self.assertIn("HARNESS_REPOSITORY: omacom/omarchy-mac-pkgs", text(ACCEPTANCE))

    def test_the_harness_runs_on_the_checked_image_with_run_scoped_state(self):
        vm = self.jobs["acceptance"]
        for line in ("OMARCHY_VM_CPUS: 8", "OMARCHY_VM_MEMORY_MB: 8192", "OMARCHY_VM_IMAGE_STATE_DIR: ${{ env.ROOT }}/state",
                     "OMARCHY_VM_EVIDENCE_DIR: ${{ env.ROOT }}/evidence", "OMARCHY_VM_RUN_ID: ${{ env.VM_RUN_ID }}",
                     "ROOT: /var/tmp/omarchy-mac-acceptance/${{ github.run_id }}-${{ github.run_attempt }}"):
            self.assertIn(line, vm)
        script = step_script(ACCEPTANCE, "Run the harness")
        self.assertIn('scripts/mac-acceptance-container "$ROOT/harness/tools/acceptance/mac-image/run" \\\n'
                      '  --image "$ROOT/image" --scenario "$SCENARIOS"', script)
        # The serial socket lives under the run directory and must stay under 100 bytes.
        root = "/var/tmp/omarchy-mac-acceptance/99999999999-99"
        self.assertLess(len(f"{root}/state/runs/99999999999-99/serial.sock"), 100)

    def test_the_image_is_downloaded_checked_and_attested_before_the_harness(self):
        body = text(ACCEPTANCE)
        order = [body.index(marker) for marker in ("- name: Download the image", "- name: Check the image",
                                                   "- name: Fetch the harness", "- name: Run the harness")]
        self.assertEqual(order, sorted(order))
        self.assertIn("run-id: ${{ inputs.image-run-id }}", self.jobs["acceptance"])
        self.assertIn("github-token: ${{ inputs.image-run-id != '' && github.token || '' }}", self.jobs["acceptance"])
        script = step_script(ACCEPTANCE, "Check the image")
        self.assertIn('[[ $actual != "$IMAGE_SHA256" ]]', script)
        verify = re.compile(r'gh attestation verify "\$\{zips\[0\]\}" (.*?)\s*(?:>|;)', re.S)
        upload_flags = verify.search(step_script(WORKFLOWS / "mac-upload.yml", "Verify the image's build attestation")).group(1)
        self.assertEqual(" ".join(verify.search(script).group(1).split()), " ".join(upload_flags.split()))

    def test_the_record_is_always_written_kept_and_gated_and_the_runner_cleaned(self):
        steps = re.findall(r"(?m)^      - (?:name: (.*)|uses: .*)$", self.jobs["acceptance"])
        names = [name for name in steps if name]
        self.assertEqual(names[-5:], ["Write the evidence record", "Keep the evidence record", "Keep the harness's logs",
                                      "Stop unless the image passed", "Remove the image and the run's disks"])
        vm = self.jobs["acceptance"]
        for step, condition in (("Write the evidence record", "always() && steps.checkout.outcome == 'success'"),
                                ("Keep the evidence record", "always() && steps.record.outcome == 'success'"),
                                ("Stop unless the image passed", "always()"),
                                ("Remove the image and the run's disks", "always()")):
            block = vm[vm.index(f"- name: {step}"):]
            self.assertRegex(block, rf"^- name: [^\n]*\n(?:        [^\n]*\n)*?        if: {re.escape(condition)}\n")
        self.assertIn("name: acceptance-evidence\n", vm)
        self.assertIn("evidence-artifact: acceptance-evidence", vm)
        self.assertIn("evidence-run-id: ${{ github.run_id }}", vm)

    def test_cleanup_refuses_any_directory_but_this_runs(self):
        script = step_script(ACCEPTANCE, "Remove the image and the run's disks")
        self.assertLess(script.index("^/var/tmp/omarchy-mac-acceptance/"), script.index("rm -rf"))
        for root in ("/", "/var/tmp", "/var/tmp/omarchy-mac-acceptance/../x", "/home/owner"):
            with self.subTest(root):
                result = subprocess.run([shutil.which("bash"), "--noprofile", "--norc", "-c", script],
                                        env={"PATH": "/nonexistent", "ROOT": root, "VM_RUN_ID": "1-1"},
                                        stdin=subprocess.DEVNULL, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("unexpected run directory", result.stdout)

    def test_the_attest_job_checks_the_record_again_and_attests_it(self):
        attest = self.jobs["attest"]
        self.assertIn("name: acceptance-evidence", attest)
        self.assertIn("scripts/mac-upload.py check-evidence", step_script(ACCEPTANCE, "Check the record again"))
        self.assertRegex(attest, r"uses: actions/attest-build-provenance@[0-9a-f]{40} # v")
        self.assertIn("subject-path: ${{ runner.temp }}/evidence/acceptance-evidence.json", attest)
        self.assertLess(attest.index("Check the record again"), attest.index("attest-build-provenance"))

    def test_a_real_upload_refuses_evidence_not_attested_by_this_workflow(self):
        script = step_script(WORKFLOWS / "mac-upload.yml", "Verify the evidence's attestation")
        self.assertIn('--signer-workflow "$GITHUB_REPOSITORY/.github/workflows/mac-acceptance.yml"', script)
        self.assertIn("--source-ref refs/heads/main --deny-self-hosted-runners", script)
        self.assertRegex(script, r'elif \[\[ \$DRY_RUN == "true" \]\]; then\n[^\n]*\n[^\n]*::warning::[^\n]*\nelse\n[^\n]*\n[^\n]*::error::[^\n]*\n  exit 1')
        body = text(WORKFLOWS / "mac-upload.yml")
        self.assertLess(body.index("- name: Verify the evidence's attestation"), body.index("- name: Upload\n"))

    def test_the_pipeline_passes_the_runner_and_the_evidence_run(self):
        pipeline = jobs(PIPELINE)
        self.assertIn("runner: ${{ inputs.runner }}", pipeline["acceptance"])
        self.assertIn("evidence-run-id: ${{ needs.acceptance.outputs.evidence-run-id }}", pipeline["upload"])
        self.assertRegex(text(PIPELINE), r"\n      runner:\n        description: [^\n]*\n        type: string\n        default: ''\n")


class Guard(unittest.TestCase):
    def guard(self, event: str = "workflow_dispatch", ref: str = "refs/heads/main", runner: str = DEFAULT_RUNNER,
              scenarios: str = "fresh-install", image: str = IMAGE_NAME,
              sha: str = SHA, run_id: str = "") -> tuple[int, str]:
        directory = Path(tempfile.mkdtemp(prefix="omarchy-acceptance-guard-"))
        self.addCleanup(shutil.rmtree, directory)
        output = directory / "output"
        output.write_text("")
        env = {"PATH": os.environ["PATH"], "EVENT": event, "GITHUB_REF": ref, "IMAGE": image, "IMAGE_SHA256": sha,
               "IMAGE_RUN_ID": run_id, "RUNNER_INPUT": runner, "SCENARIOS": scenarios, "DEFAULT_RUNNER": DEFAULT_RUNNER,
               "GITHUB_OUTPUT": str(output)}
        result = subprocess.run(["bash", "--noprofile", "--norc", "-c", step_script(ACCEPTANCE, "Refuse anything but a main run")],
                                cwd=ROOT, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True)
        self.output = result.stdout + result.stderr
        return result.returncode, output.read_text()

    def test_a_main_dispatch_passes_with_the_lab_runner(self):
        self.assertEqual(self.guard(), (0, f"runner={DEFAULT_RUNNER}\n"), self.output)
        self.assertEqual(self.guard(run_id="38555025363")[0], 0, self.output)

    def test_an_empty_runner_is_the_default_and_a_label_becomes_a_list(self):
        self.assertEqual(self.guard(runner="")[1], f"runner={DEFAULT_RUNNER}\n")
        self.assertEqual(self.guard(runner='"namespace-profile-mac-acceptance"')[1],
                         'runner=["namespace-profile-mac-acceptance"]\n')

    def test_pull_requests_never_reach_the_runner(self):
        for event in ("pull_request", "pull_request_target"):
            with self.subTest(event):
                status, output = self.guard(event=event)
                self.assertNotEqual(status, 0)
                self.assertEqual(output, "")

    def test_only_main_reaches_the_runner(self):
        for ref in ("refs/heads/feature", "refs/tags/v2.2.0", "refs/pull/1/merge", "refs/heads/main-x"):
            with self.subTest(ref):
                self.assertEqual(self.guard(ref=ref), (1, ""))

    def test_malformed_inputs_never_reach_the_runner(self):
        for change in ({"runner": "not json"}, {"runner": "[]"}, {"runner": '["a b"]'}, {"runner": '{"group": "x"}'},
                       {"runner": '["self-hosted", 1]'}, {"scenarios": "fresh-install;id"}, {"scenarios": ""},
                       {"scenarios": "--keep"}, {"image": "../etc"}, {"sha": "b" * 63}, {"run_id": "12x"},
                       {"image": IMAGE_NAME.rsplit("-", 1)[0]}, {"sha": "b" * 64}):
            with self.subTest(change):
                status, output = self.guard(**change)
                self.assertNotEqual(status, 0)
                self.assertEqual(output, "")


class Gate(unittest.TestCase):
    """The VM job's last decision: it fails unless the record passes."""

    def setUp(self) -> None:
        self.directory = Path(tempfile.mkdtemp(prefix="omarchy-release-pipeline-"))
        self.addCleanup(shutil.rmtree, self.directory)
        self.record = self.directory / "acceptance-evidence.json"

    def gate(self) -> tuple[int, str]:
        output = self.directory / "output"
        output.write_text("")
        env = {"PATH": os.environ["PATH"], "IMAGE": IMAGE_NAME, "IMAGE_SHA256": SHA,
               "RECORD": str(self.record), "GITHUB_OUTPUT": str(output),
               "GITHUB_STEP_SUMMARY": str(self.directory / "summary")}
        result = subprocess.run(["bash", "--noprofile", "--norc", "-c", step_script(ACCEPTANCE, "Stop unless the image passed")],
                                cwd=ROOT, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True)
        self.stderr = result.stderr
        return result.returncode, output.read_text()

    def test_the_gate_passes_only_a_passing_record_for_the_image(self):
        self.record.write_text(json.dumps(fixture.evidence(SHA, RUN_URL)))
        self.assertEqual(self.gate(), (0, "result=pass\n"), self.stderr)
        self.assertIn("first-boot: pass", (self.directory / "summary").read_text())
        self.record.write_text(json.dumps(fixture.evidence("b" * 64, RUN_URL)))
        self.assertEqual(self.gate(), (1, "result=fail\n"), self.stderr)

    def test_a_failing_record_fails_the_job(self):
        self.record.write_text(json.dumps({**fixture.evidence(SHA, RUN_URL), "result": "fail", "reason": "x"}))
        self.assertEqual(self.gate(), (1, "result=fail\n"))

    def test_no_record_fails_the_job(self):
        self.assertEqual(self.gate(), (1, "result=fail\n"))


class Record(unittest.TestCase):
    """scripts/mac-acceptance-record.py, from the harness's run.txt to the record."""

    def setUp(self) -> None:
        self.directory = Path(tempfile.mkdtemp(prefix="omarchy-acceptance-record-"))
        self.addCleanup(shutil.rmtree, self.directory)

    def write(self, run_txt: str | None, status: str, scenarios: str = "fresh-install", reason: str = "",
              runner: str = "runs-on [\"omarchy-m2-lab\"], runner lab, host omarchy-m2") -> tuple[int, dict]:
        args = [sys.executable, "-I", str(SCRIPTS / "mac-acceptance-record.py"), "--sha256", SHA, "--scenarios", scenarios,
                "--harness-status", status, "--harness-commit", HARNESS_COMMIT, "--runner", runner, "--run-url", RUN_URL,
                "--image", IMAGE_NAME, "--reason", reason,
                "--out", str(self.directory / "out" / "acceptance-evidence.json")]
        if run_txt is not None:
            (self.directory / "run.txt").write_text(run_txt)
            args += ["--run-txt", str(self.directory / "run.txt")]
        result = subprocess.run(args, capture_output=True, text=True)
        self.output = result.stdout + result.stderr
        out = self.directory / "out" / "acceptance-evidence.json"
        return result.returncode, json.loads(out.read_text()) if out.exists() else {}

    @staticmethod
    def results(record: dict) -> dict[str, str]:
        return {item["name"]: item["result"] for item in record["scenarios"]}

    def test_a_passing_run_is_a_record_both_gates_take(self):
        status, record = self.write(PASSING_RUN, "0")
        self.assertEqual(status, 0, self.output)
        self.assertEqual(record["result"], "pass", record)
        self.assertEqual(self.results(record), {"first-boot": "pass", "conversion": "pass", "second-boot": "pass"})
        self.assertEqual((record["image_sha256"], record["harness_commit"], record["run_url"]), (SHA, HARNESS_COMMIT, RUN_URL))
        self.assertNotIn("reason", record)
        upload.check_evidence(record, SHA, RUN_URL)
        catalog.check_evidence(record, SHA)

    def test_a_not_ok_check_fails_its_scenario_and_the_record(self):
        run = PASSING_RUN.replace("ok - conversion: encrypt.state finished", "not ok - conversion: temporary key left")
        status, record = self.write(run, "1")
        self.assertEqual(status, 0)
        self.assertEqual(record["result"], "fail")
        self.assertEqual(self.results(record), {"first-boot": "pass", "conversion": "fail", "second-boot": "pass"})
        self.assertEqual(record["reason"], "the harness exited 1")
        self.assertRaises(upload.Refusal, upload.check_evidence, record, SHA)

    def test_a_scenario_the_run_never_reached_fails(self):
        run = PASSING_RUN.split("ok - conversion: encrypt")[0] + "not ok - conversion: no LUKS header\n"
        _, record = self.write(run, "1")
        self.assertEqual(self.results(record), {"first-boot": "pass", "conversion": "fail", "second-boot": "fail"})

    def test_a_cancelled_run_blames_the_scenario_that_was_running(self):
        run = PASSING_RUN.split("ok - conversion: encrypt")[0]
        _, record = self.write(run, "143")
        self.assertEqual(self.results(record), {"first-boot": "pass", "conversion": "fail", "second-boot": "fail"})
        self.assertEqual(record["result"], "fail")

    def test_an_image_that_failed_its_checks_is_a_failing_record(self):
        status, record = self.write(None, "", reason="the image artifact did not match image-sha256")
        self.assertEqual(status, 0, self.output)
        self.assertEqual((record["result"], record["reason"], record["harness_status"]),
                         ("fail", "the image artifact did not match image-sha256", None))
        self.assertEqual(self.results(record), {"first-boot": "fail", "conversion": "fail", "second-boot": "fail"})
        self.assertRaisesRegex(catalog.Refusal, "did not pass", catalog.check_evidence, record, SHA)

    def test_a_harness_that_never_ran_fails_even_without_a_reason(self):
        _, record = self.write("", "")
        self.assertEqual((record["result"], record["reason"]), ("fail", "the harness did not run"))

    def test_a_skipped_scenario_never_passes_the_record(self):
        run = PASSING_RUN.replace("scenarios=first-boot conversion second-boot", "scenarios=first-boot conversion second-boot update")
        run += "skip - update: the image has no update-verify\n"
        _, record = self.write(run, "0", scenarios="fresh-install,update")
        self.assertEqual(self.results(record)["update"], "skip")
        self.assertEqual(record["result"], "fail")
        self.assertIn("update skip", record["reason"])

    def test_a_pass_without_the_required_scenarios_fails(self):
        run = "scenarios=first-boot\n" + "\n".join(line for line in PASSING_RUN.splitlines() if "first-boot:" in line) + "\n"
        _, record = self.write(run, "0", scenarios="first-boot")
        self.assertEqual(self.results(record), {"first-boot": "pass"})
        self.assertEqual(record["result"], "fail")
        self.assertIn("the upload would refuse this record", record["reason"])

    def test_the_request_is_expanded_as_the_harness_expands_it_when_it_wrote_none(self):
        _, record = self.write("", "1", scenarios="second-boot,fresh-install")
        self.assertEqual(list(self.results(record)), ["first-boot", "conversion", "second-boot"])

    def test_the_runner_is_cut_to_what_the_gates_take(self):
        _, record = self.write(PASSING_RUN, "0", runner="x" * 300)
        self.assertEqual(len(record["runner"]), 200)
        self.assertEqual(record["result"], "pass")

    def test_malformed_arguments_write_nothing(self):
        for change in (("--sha256", "nope"), ("--harness-commit", "abc"), ("--run-url", "http://x"),
                       ("--harness-status", "x"), ("--scenarios", "a;b")):
            with self.subTest(change):
                args = {"--sha256": SHA, "--harness-commit": HARNESS_COMMIT, "--run-url": RUN_URL,
                        "--harness-status": "0", "--scenarios": "fresh-install", **dict([change])}
                out = self.directory / f"bad-{change[0]}.json"
                result = subprocess.run([sys.executable, "-I", str(SCRIPTS / "mac-acceptance-record.py"),
                                         *[item for pair in args.items() for item in pair], "--runner", "r",
                                         "--out", str(out)], capture_output=True, text=True)
                self.assertEqual(result.returncode, 2)
                self.assertFalse(out.exists())


def condition(job: str) -> str:
    """A job's if:, a folded block or one line, as one line."""
    match = re.search(r"^    if: >-\n((?:      .*\n?)+)", job, re.M)
    if match:
        return " ".join(line.strip() for line in match.group(1).splitlines())
    return field(job, "if")


def commands(script: str, tool: str) -> list[str]:
    """Each command line of SCRIPT that runs TOOL, its continuation lines joined."""
    joined = re.sub(r"\\\n\s*", " ", script)
    return [line.strip() for line in joined.splitlines() if tool in line]


class NativeRecovery(unittest.TestCase):
    """Every image the pipeline builds carries the native Recovery app: mac-image.yml builds it on macOS
    (recovery-app.yml) and passes it to the resolver and the builder. The app finishes every install
    with it; an edge image without it (pipeline run 39228692384) could not complete an install."""

    def setUp(self) -> None:
        self.jobs = jobs(IMAGE)
        self.tmp = tempfile.TemporaryDirectory()
        self.work = Path(self.tmp.name) / "work"
        (self.work / "evidence").mkdir(parents=True)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_the_image_job_waits_for_the_recovery_app(self):
        self.assertEqual(list(self.jobs), ["check", "recovery", "build", "attest"])
        self.assertEqual(field(self.jobs["recovery"], "needs"), "check")
        self.assertEqual(condition(self.jobs["check"]), condition(self.jobs["build"]))
        self.assertEqual(field(self.jobs["recovery"], "uses"), "./.github/workflows/recovery-app.yml")
        self.assertEqual(field(self.jobs["build"], "needs"), "recovery")
        self.assertIn("RECOVERY_SHA256: ${{ needs.recovery.outputs.manifest-sha256 }}", self.jobs["build"])
        self.assertIn("name: ${{ needs.recovery.outputs.artifact }}", self.jobs["build"])
        # Nothing builds for a run that builds no image, and no pull request starts either.
        self.assertEqual(condition(self.jobs["recovery"]), condition(self.jobs["build"]))
        self.assertIn("github.ref == 'refs/heads/main'", condition(self.jobs["recovery"]))
        self.assertRegex(self.jobs["recovery"], r"(?m)^    permissions:\n      contents: read$")

    def test_the_resolver_and_the_builder_both_take_the_recovery_app(self):
        workflow = text(IMAGE)
        resolves = commands(workflow, "mac-image-inputs resolve")
        builds = commands(workflow, "build-mac-image ")
        self.assertEqual(len(resolves), 1, resolves)
        self.assertEqual(len(builds), 1, builds)
        for command in (*resolves, *builds):
            with self.subTest(command):
                self.assertIn('--recovery-app "$WORK/recovery"', command)
        self.assertIn("--channel-set", resolves[0])

    def test_the_pipeline_and_edge_dispatch_build_through_mac_image(self):
        # edge-dispatch.yml starts the pipeline, whose build is mac-image.yml: automatic runs build the app too.
        self.assertIn("gh workflow run mac-release-pipeline.yml", text(WORKFLOWS / "edge-dispatch.yml"))
        self.assertEqual(field(jobs(PIPELINE)["build"], "uses"), "./.github/workflows/mac-image.yml")
        # The manual qualification builds the same app the same way.
        self.assertEqual(field(jobs(WORKFLOWS / "recovery-image.yml")["recovery"], "uses"),
                         "./.github/workflows/recovery-app.yml")

    def test_the_recovery_app_is_built_on_macos_and_recorded(self):
        job = jobs(RECOVERY_APP)["recovery"]
        self.assertEqual(runs_on(job), "macos-26")
        self.assertIn("DEVELOPER_DIR: /Applications/Xcode_26.2.app/Contents/Developer", job)
        script = step_script(RECOVERY_APP, "Build and record the Recovery source and native tools")
        for line in ('bash Recovery/build-recovery.sh "$out/template"', "git rev-parse HEAD)",
                     "git rev-parse HEAD:Recovery)", "recovery_app_manifest_sha256=$digest",
                     'echo "manifest-sha256=$digest" >>"$GITHUB_OUTPUT"', '"$INSTALLER_RECOVERY_APP_NAME.app" omarchy-recovery-app.json'):
            self.assertIn(line, script)
        self.assertIn("manifest-sha256: ${{ steps.build.outputs.manifest-sha256 }}", job)
        self.assertIn("name: native-recovery-input", job)
        self.assertNotIn("secrets.", text(RECOVERY_APP))

    def recovery_input(self) -> str:
        """The recovery job's artifact as the image job downloads it, and its inventory digest."""
        template = Path(self.tmp.name) / "template"
        digest = image_fixtures.make_recovery_app(template)
        download = self.work / "recovery-input"
        download.mkdir()
        subprocess.run(["tar", "-cf", str(download / "native-recovery.tar"), "-C", str(template),
                        image_fixtures.recovery_app.APP, "omarchy-recovery-app.json"], check=True)
        (download / "source.txt").write_text(f"source_commit={'a' * 40}\nrecovery_app_manifest_sha256={digest}\n")
        return digest

    def run_step(self, name: str, digest: str, cwd: Path = ROOT, path: str = "",
                 lane: tuple[str, str, str] = ("edge", "", "")) -> subprocess.CompletedProcess:
        env = {"PATH": path + os.environ["PATH"], "WORK": str(self.work), "RECOVERY_SHA256": digest,
               "LANE": lane[0], "RELEASE_TAG": lane[1], "MAC_REVISION": lane[2]}
        return subprocess.run(["bash", "--noprofile", "--norc", "-e", "-c", step_script(IMAGE, name)], cwd=cwd,
                              env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True)

    def test_the_image_job_takes_only_the_app_the_recovery_job_built(self):
        digest = self.recovery_input()
        result = self.run_step("Unpack the native Recovery app", digest)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.work / "recovery" / image_fixtures.recovery_app.APP).is_dir())
        self.assertTrue((self.work / "evidence" / "recovery-source.txt").is_file())
        for wrong in ("0" * 64, ""):
            with self.subTest(digest=wrong):
                shutil.rmtree(self.work / "recovery")
                self.assertNotEqual(self.run_step("Unpack the native Recovery app", wrong).returncode, 0)

    def stub_tools(self, pinned: str) -> Path:
        """A checkout whose resolver and builder record their arguments; the resolver pins PINNED."""
        checkout = Path(self.tmp.name) / "checkout"
        tools = checkout / "image-builder" / "bin"
        tools.mkdir(parents=True)
        log = Path(self.tmp.name) / "calls"
        (tools / "mac-image-inputs").write_text(
            f'printf "mac-image-inputs %s\\n" "$*" >>{log}\n'
            f'printf "format=3\\nrecovery_app_manifest_sha256=%s\\n" {pinned} >"$2"\n')
        (tools / "build-mac-image").write_text(f'printf "build-mac-image %s\\n" "$*" >>{log}\n')
        return checkout

    def test_the_resolver_must_pin_the_app_the_build_then_takes(self):
        digest = "a" * 64
        checkout = self.stub_tools(digest)
        for step in ("Resolve the lane's inputs", "Build the image"):
            result = self.run_step(step, digest, cwd=checkout)
            self.assertEqual(result.returncode, 0, result.stderr)
        calls = (Path(self.tmp.name) / "calls").read_text().splitlines()
        recovery = f"--recovery-app {self.work}/recovery"
        self.assertEqual(len(calls), 2)
        self.assertTrue(calls[0].startswith(f"mac-image-inputs resolve {self.work}/inputs --channel-set --channel edge"))
        self.assertIn(recovery, calls[0])
        self.assertTrue(calls[1].startswith(f"build-mac-image --inputs {self.work}/inputs {recovery} "), calls[1])

    def test_an_rc_build_resolves_its_tag_and_revision(self):
        digest = "a" * 64
        checkout = self.stub_tools(digest)
        result = self.run_step("Resolve the lane's inputs", digest, cwd=checkout, lane=("rc", "v4.5.0-rc2", "2"))
        self.assertEqual(result.returncode, 0, result.stderr)
        call = (Path(self.tmp.name) / "calls").read_text()
        self.assertTrue(call.startswith(f"mac-image-inputs resolve {self.work}/inputs --channel-set --channel rc "
                                        "--release-tag v4.5.0-rc2 --mac-revision 2 "), call)
        (Path(self.tmp.name) / "calls").unlink()
        result = self.run_step("Resolve the lane's inputs", digest, cwd=checkout, lane=("stable", "v4.5.0", "1"))
        self.assertEqual(result.returncode, 0, result.stderr)
        call = (Path(self.tmp.name) / "calls").read_text()
        self.assertTrue(call.startswith(f"mac-image-inputs resolve {self.work}/inputs --channel-set --channel stable "
                                        "--release-tag v4.5.0 --mac-revision 1 "), call)
        result = self.run_step("Resolve the lane's inputs", digest, cwd=checkout, lane=("beta", "v4.5.0", ""))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("the lane must be edge, rc or stable", result.stdout + result.stderr)

    def test_inputs_pinning_another_app_stop_the_build(self):
        checkout = self.stub_tools("b" * 64)
        result = self.run_step("Resolve the lane's inputs", "a" * 64, cwd=checkout)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not pin the Recovery app built for this run", result.stdout + result.stderr)

    def test_the_records_check_requires_the_native_recovery_declaration(self):
        script = step_script(IMAGE, "Check the records")
        self.assertIn('jq -e \'.os_list[0].recovery_gui == "omarchy-native-v1"\'', script)
        self.assertIn('"$WORK/evidence/recovery-source.txt"', step_script(IMAGE, "Stage the image"))


class BuilderRef(unittest.TestCase):
    """A 4.5 respin builds with the last image-builder that pins asahi-alarm (builder-ref): a commit on main only."""

    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name)
        git = lambda *args: subprocess.run(["git", "-C", str(self.repo), *args], check=True, capture_output=True, text=True).stdout.strip()
        self.git = git
        git("init", "-q", "-b", "main")
        git("-c", "user.name=t", "-c", "user.email=t@invalid", "commit", "-q", "--allow-empty", "-m", "old")
        self.old = git("rev-parse", "HEAD")
        git("-c", "user.name=t", "-c", "user.email=t@invalid", "commit", "-q", "--allow-empty", "-m", "new")
        git("update-ref", "refs/remotes/origin/main", "HEAD")
        git("checkout", "-q", "-b", "side", self.old)
        git("-c", "user.name=t", "-c", "user.email=t@invalid", "commit", "-q", "--allow-empty", "-m", "side")
        self.side = git("rev-parse", "HEAD")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def check(self, ref: str, checked_out: str, lane: str = "rc") -> subprocess.CompletedProcess:
        self.git("checkout", "-q", "--detach", checked_out)
        env = {"PATH": os.environ["PATH"], "BUILDER_REF": ref, "LANE": lane}
        return subprocess.run(["bash", "--noprofile", "--norc", "-e", "-c", step_script(IMAGE, "Check the builder")],
                              cwd=self.repo, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True)

    def early_check(self, ref: str, lane: str) -> subprocess.CompletedProcess:
        env = {"PATH": os.environ["PATH"], "BUILDER_REF": ref, "LANE": lane}
        script = step_script(IMAGE, "Refuse a lane or builder the build would refuse")
        return subprocess.run(["bash", "--noprofile", "--norc", "-e", "-c", script],
                              env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True)

    def test_both_workflows_take_the_builder_ref(self):
        self.assertIn("builder-ref: ${{ inputs.builder-ref }}", jobs(PIPELINE)["build"])
        self.assertIn("ref: ${{ inputs.builder-ref }}", jobs(IMAGE)["build"])
        self.assertIn("BUILDER_REF: ${{ inputs.builder-ref }}", jobs(IMAGE)["build"])

    def test_an_earlier_main_commit_builds_an_rc_or_stable_respin(self):
        self.assertEqual(self.check("", self.old, "edge").returncode, 0)
        for lane in ("rc", "stable"):
            with self.subTest(lane=lane):
                result = self.check(self.old, self.old, lane)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_an_edge_image_builds_with_mains_builder(self):
        result = self.check(self.old, self.old, "edge")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("rc or stable respin only", result.stdout + result.stderr)

    def test_the_image_workflow_refuses_a_bad_builder_ref_before_the_recovery_app(self):
        self.assertIn("LANE: ${{ inputs.lane || 'edge' }}", jobs(IMAGE)["check"])
        self.assertIn("BUILDER_REF: ${{ inputs.builder-ref }}", jobs(IMAGE)["check"])
        for ref, lane in (("", "edge"), ("", "rc"), (self.old, "rc"), (self.old, "stable")):
            with self.subTest(ref=ref, lane=lane):
                result = self.early_check(ref, lane)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for ref, lane, message in ((self.old, "edge", "rc or stable respin only"),
                                   (self.old[:12], "rc", "full commit sha"), ("main", "stable", "full commit sha"),
                                   ("", "beta", "the lane must be edge, rc or stable")):
            with self.subTest(ref=ref, lane=lane):
                result = self.early_check(ref, lane)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stdout + result.stderr)

    def test_a_branch_commit_or_a_short_ref_does_not(self):
        for ref, checked_out in ((self.side, self.side), (self.old[:12], self.old), ("main", self.old)):
            with self.subTest(ref=ref):
                result = self.check(ref, checked_out)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("builder-ref", result.stdout + result.stderr)


class Plan(unittest.TestCase):
    def plan(self, dry_run: str, ref: str, event: str = "workflow_dispatch") -> int:
        env = {"PATH": os.environ["PATH"], "DRY_RUN": dry_run, "GITHUB_REF": ref, "EVENT": event,
               "RELEASE_TAG": "", "MAC_REVISION": "", "BUILDER_REF": "", "GITHUB_OUTPUT": os.devnull}
        return subprocess.run(["bash", "--noprofile", "--norc", "-c", step_script(PIPELINE, "Refuse a run off main")], env=env,
                              stdin=subprocess.DEVNULL, capture_output=True).returncode

    def test_the_plan_reads_the_runs_own_dry_run_input(self):
        plan = jobs(PIPELINE)["plan"]
        self.assertIn("DRY_RUN: ${{ inputs.dry-run }}", plan)
        self.assertIn("EVENT: ${{ github.event_name }}", plan)

    def test_every_run_starts_only_from_main(self):
        # The image builds only from main: a dry run elsewhere would skip
        # every job and pass, having tested nothing.
        self.assertEqual(self.plan("false", "refs/heads/main"), 0)
        self.assertEqual(self.plan("true", "refs/heads/main"), 0)
        self.assertNotEqual(self.plan("false", "refs/heads/feature"), 0)
        self.assertNotEqual(self.plan("false", "refs/tags/v2.2.0"), 0)
        self.assertNotEqual(self.plan("true", "refs/heads/feature"), 0)

    def test_pull_requests_never_run_it(self):
        for event in ("pull_request", "pull_request_target"):
            self.assertNotEqual(self.plan("true", "refs/heads/main", event), 0)


class Config(unittest.TestCase):
    def setUp(self) -> None:
        self.config = json.loads(CONFIG.read_text())

    def test_the_engine_is_the_one_the_app_pins(self):
        # The config names no engine: the run takes the one the source lock
        # pins, which build-app.sh and the app also read.
        self.assertEqual(set(self.config["engine"]), {"downstreamRevision"})
        engine = catalog.pipeline_engine(self.config["engine"])
        build_app = (ROOT / "Packaging" / "build-app.sh").read_text()
        self.assertIn('python3 "$script_directory/read-validation-engine.py"', build_app)
        name, digest, size = subprocess.check_output(
            [sys.executable, str(ROOT / "Packaging/read-validation-engine.py")], text=True
        ).split()
        self.assertEqual((name, digest, int(size)),
                         (engine["fileName"], engine["sha256"], engine["sizeBytes"]))
        lock = json.loads((ROOT / "Engine" / "source-lock.json").read_text())
        self.assertEqual((lock["validation_artifact"]["filename"], lock["validation_artifact"]["size_bytes"],
                          lock["validation_artifact"]["sha256"], lock["downstream_overlay"]["version"]),
                         (engine["fileName"], engine["sizeBytes"], engine["sha256"], engine["version"]))
        # Served from the catalog base, where mac-mirror.yml copies the engine
        # from its published engine-<version> release.
        self.assertEqual(engine["url"], f"{catalog.identity()['INSTALLER_CATALOG_BASE']}/engine/"
                                        f"{engine['version']}/{engine['fileName']}")
        self.assertTrue(engine["url"].startswith(tuple(catalog.artifact_bases())))
        template = json.loads((SCRIPTS / "release-inputs.template.json").read_text())
        self.assertEqual(engine["downstreamRevision"], template["downstream_revision"])

    def test_the_config_cannot_pin_an_engine_of_its_own(self):
        with self.assertRaises(catalog.Refusal):
            catalog.pipeline_engine({**self.config["engine"], "version": "v0.9.2-omarchy.28"})

    def test_the_app_block_is_unset_or_one_the_catalog_takes(self):
        self.assertEqual(set(self.config), {"engine", "installer"})
        if self.config["installer"] is not None:
            catalog.check_installer(self.config["installer"])



@unittest.skipIf(shutil.which("jq") is None, "jq is required")
class CatalogInputs(unittest.TestCase):
    """The catalog-inputs step: it runs before the upload, so it decides
    whether a real run may make anything public."""

    def setUp(self) -> None:
        self.directory = Path(tempfile.mkdtemp(prefix="omarchy-release-pipeline-"))
        self.addCleanup(shutil.rmtree, self.directory)
        self.engine = json.loads(CONFIG.read_text())["engine"]
        self.pinned = catalog.pipeline_engine(self.engine)

    def run_step(self, installer, dry_run: str, engine=None, lane: str = "stable") -> tuple[int, str]:
        config = self.directory / "config.json"
        config.write_text(json.dumps({"engine": engine or self.engine, "installer": installer}))
        output = self.directory / "output"
        output.write_text("")
        env = {"PATH": os.environ["PATH"], "DRY_RUN": dry_run, "PIPELINE_CONFIG": str(config),
               "GITHUB_OUTPUT": str(output), "LANE": lane}
        result = subprocess.run(["bash", "--noprofile", "--norc", "-c", step_script(PIPELINE, "Read the engine and app blocks")],
                                cwd=ROOT, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True)
        return result.returncode, output.read_text() + result.stdout + result.stderr

    def installer(self) -> dict:
        return {"minimumVersion": "2.3.17", "latestVersion": "2.3.17",
                "downloadURL": f"https://github.com/{catalog.stopgap_repo()}/releases/download/v2.3.17/app.dmg"}

    def test_a_real_run_without_an_app_release_stops_before_the_upload(self):
        status, output = self.run_step(None, "false")
        self.assertNotEqual(status, 0)
        self.assertIn("names no app release", output)

    def test_a_dry_run_without_an_app_release_goes_on(self):
        self.assertEqual(self.run_step(None, "true")[0], 0)

    def test_a_malformed_block_stops_a_real_run(self):
        for installer, engine in (({**self.installer(), "minimumVersion": "2.0.0"}, None),
                                  # An app older than 2.3.0 passes no decoder to the pinned engine.
                                  ({**self.installer(), "minimumVersion": "2.2.0"}, None),
                                  ({**self.installer(), "downloadURL": "https://example.invalid/app.dmg"}, None),
                                  (self.installer(), {**self.engine, "downstreamRevision": "nope"}),
                                  (self.installer(), {**self.engine, "sha256": "0" * 64})):
            with self.subTest(installer=installer, engine=engine):
                self.assertNotEqual(self.run_step(installer, "false", engine)[0], 0)

    def test_the_app_floor_survives_the_catalogs_engine_normalization(self):
        # build_catalog passes check_engine's output, whose digest sits under artifact.
        normalized = catalog.check_engine(self.pinned)
        self.assertEqual(catalog.engine_app_floor(normalized), (2, 3, 0))
        with self.assertRaisesRegex(catalog.Refusal, "needs app 2.3.0 or later"):
            catalog.check_installer({**self.installer(), "minimumVersion": "2.2.0"}, normalized)
        self.assertEqual(catalog.check_installer({**self.installer(), "minimumVersion": "2.3.0"}, normalized)["minimumVersion"], "2.3.0")

    def test_an_edge_run_needs_its_macs_app_floor_before_the_upload(self):
        # Every lane offers the MacBook Neo (apple,j700), and edge also offers
        # the M4 Macs; all of them require app 2.3.17 or newer.
        older = {"minimumVersion": "2.3.16", "latestVersion": "2.3.17",
                 "downloadURL": f"https://github.com/{catalog.stopgap_repo()}/releases/download/v2.3.17/app.dmg"}
        status, output = self.run_step(older, "false", lane="edge")
        self.assertNotEqual(status, 0)
        self.assertIn("apple,j616s needs app 2.3.17 or newer", output)
        self.assertIn("apple,j700 needs app 2.3.17 or newer", output)
        for lane in ("rc", "stable"):
            status, output = self.run_step(older, "false", lane=lane)
            self.assertNotEqual(status, 0, lane)
            self.assertIn("apple,j700 needs app 2.3.17 or newer", output)
        for lane in ("edge", "rc", "stable"):
            status, output = self.run_step(self.installer(), "false", lane=lane)
            self.assertEqual(status, 0, output)

    def test_a_good_block_becomes_the_catalogs_inputs(self):
        status, output = self.run_step(self.installer(), "false")
        self.assertEqual(status, 0, output)
        lines = dict(line.split("=", 1) for line in output.splitlines() if "=" in line and not line.startswith("::"))
        self.assertEqual(json.loads(lines["engine"]), self.pinned)
        self.assertEqual(json.loads(lines["installer"]), self.installer())

if __name__ == "__main__":
    unittest.main()
